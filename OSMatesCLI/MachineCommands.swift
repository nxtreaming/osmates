import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform
import OSMatesXPC

extension VirtualMachineCommand {
    struct Create: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a machine from an image.",
            discussion: """
                With no options, makes a Debian 13 machine. `osmates vm images` lists the other systems and their \
                defaults.

                Windows needs Microsoft's Windows 11 ISO for Arm in --iso, and a password from --password-stdin. \
                macOS downloads Apple's newest restore image, tens of gigabytes, unless --ipsw names one. From macOS \
                27 on, on a Mac with macOS 27 or later, it needs --password-stdin too, as a Linux desktop does. A \
                Linux server takes one if you give it.

                Control-C deletes the unfinished machine and keeps the download. A creation that failed or stopped \
                with osmatesd goes on with --resume, or goes with `osmates vm delete`. With --start, osmatesd \
                starts the machine once it is made, also when osmatesd restarted during the creation.

                Each system's options: https://osmates.com/docs/create-machine

                Examples:
                $ osmates vm create dev --start
                $ osmates vm create "Build Server" --image ubuntu-26.04 --memory 8G
                $ printf '%s\\n' "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin
                $ printf '%s\\n' "$PASSWORD" | osmates vm create desk --image ubuntu-26.04-desktop --password-stdin
                """
        )

        @Argument(help: "The machine's name as OSMates shows it, such as \"Build Server\": up to 64 characters.")
        var name: String

        @Option(
            name: .customLong("host-name"),
            help: ArgumentHelp(
                "Its host name, for ssh and the guest: lowercase letters, digits and hyphens. Default: made from the "
                    + "name, as build-server.",
                valueName: "host-name"))
        var hostName: String?

        @Option(
            help: ArgumentHelp(
                "An image from `osmates vm images`, the path of an arm64 disk image, or its https URL with --checksum.",
                discussion: "A disk image is qcow2, RAW, RAW in xz or ASIF."))
        var image = GuestImage.defaultID

        @Option(
            help:
                "With an https --image: sha256:<hex>, sha512:<hex>, a bare digest, or the https URL of a checksum file."
        )
        var checksum: String?

        @Option(
            name: .customLong("user-data"),
            help: ArgumentHelp(
                "A cloud-init user-data file of at most 1 MiB, for a Linux cloud or disk image.",
                discussion: """
                    It applies at the first boot, with the user-data OSMates writes. A locale, time zone or keyboard \
                    it sets wins over the one OSMates sets.
                    """))
        var userData: String?

        @Option(help: "The number of virtual CPUs. Default: the image's.")
        var cpus: Int?

        @Option(help: "Memory, such as 4G or 512M. Default: the image's.")
        var memory: ByteCount?

        @Option(help: "The root disk's size, such as 32G. Default: the image's.")
        var disk: ByteCount?

        @Option(help: "A screen of this size, such as 1600x900, with a keyboard and pointer.")
        var display: DisplaySize?

        @Option(help: "With --display: 1 to draw at 100%, or 2 at 200% in a window of half the points. Default: 1.")
        var scale: Int?

        @Flag(
            name: .customLong("3d"), inversion: .prefixedNo,
            help: ArgumentHelp(
                "Draw the display with the Mac's GPU: OpenGL ES 3.0 and Vulkan on Linux, Direct3D 11 and Vulkan on "
                    + "Windows. Default: on for Windows, ubuntu-26.04-desktop, debian-13-desktop, omarchy and "
                    + "fedora-44-workstation-iso.",
                discussion: """
                    A Linux machine with 3D can't be suspended or keep its memory in a snapshot. On Windows, a suspend \
                    or a snapshot with memory restarts the GPU, and most open apps quit, as Windows' own apps draw \
                    with it too.
                    """))
        var graphics3D: Bool?

        @Flag(
            name: .customLong("secure-boot"), inversion: .prefixedNo,
            help: ArgumentHelp(
                "Linux: Secure Boot with Apple's default keys. Default: on when the image's boot loader is signed "
                    + "under Microsoft's 2011 UEFI CA.",
                discussion: """
                    Debian's and Ubuntu's loaders are. Fedora 44's is signed under the 2023 CA alone. --secure-boot \
                    turns it on for any signed loader. The *-iso images take neither flag.
                    """))
        var secureBoot: Bool?

        @Option(
            help: ArgumentHelp(
                "A Linux machine's engine: hypervisor for the OSMates engine, or virtualization for Apple "
                    + "Virtualization. Default: hypervisor for a desktop or an ISO you install, virtualization otherwise.",
                discussion: """
                    The OSMates engine has 3D acceleration on every macOS OSMates runs on, sound, a camera, a \
                    security key, up to 4 displays and the Mac's battery. Apple Virtualization has Rosetta, and from \
                    macOS 27 Secure Boot and 3D acceleration, with up to 4 displays. `osmates vm images` names each \
                    image's engines; `osmates vm info` names a machine's.
                    """,
                valueName: "engine"))
        var engine: EngineArgument?

        @Option(help: "The guest account's name. Default: your user name.")
        var user: String?

        @Option(name: .customLong("ssh-key"), help: "A public key file to accept for SSH logins. Repeat for more.")
        var sshKeys: [String] = []

        @Option(
            help: ArgumentHelp(
                "macOS: a restore image (IPSW) file to install instead of the newest one.",
                discussion: "One older than macOS 27, or any on a Mac older than macOS 27, runs Setup Assistant in the "
                    + "machine's window, which asks for the account."))
        var ipsw: String?

        @Option(
            help: ArgumentHelp(
                "Windows: Microsoft's Windows 11 ISO for Arm. linux-iso: the arm64 ISO to install from.",
                discussion: """
                    OSMates checks a Windows ISO before it copies anything, and says why when it can't install from \
                    it. linux-iso puts the ISO in the DVD drive, and you install in the machine's window. It copies \
                    the ISO only for Apple Virtualization, when the ISO is on another volume than the machine: the \
                    copy takes the ISO's size until you eject it.
                    """))
        var iso: String?

        @Flag(
            help: ArgumentHelp(
                "Read the account's password from standard input: Windows, Linux desktops and macOS 27 on a Mac "
                    + "with macOS 27 need one.",
                discussion: """
                    OSMates keeps a macOS or Windows password in your Keychain, to sign in. A Linux password is \
                    hashed on this Mac for the guest and never kept. It signs in at the guest's screen and console; \
                    SSH takes keys only.
                    """))
        var passwordStdin = false

        @Option(
            help: ArgumentHelp(
                "Windows: pro, home, home-single-language, pro-workstations, pro-education, education or enterprise. "
                    + "Default: pro.",
                discussion: """
                    The ISO decides which editions there are. Home needs your product key from --product-key-stdin. \
                    Pro for Workstations, Pro Education, Education and Enterprise install as Pro and upgrade at the \
                    first sign-in with Microsoft's setup key, which activates nothing.
                    """))
        var edition: String?

        @Flag(
            name: .customLong("product-key-stdin"),
            help:
                "Windows: read your product key from standard input, on the line after the password with --password-stdin."
        )
        var productKeyStdin = false

        @Option(
            help: ArgumentHelp(
                "The guest's language. Default: this Mac's, or for Windows the ISO's.",
                discussion: """
                    macOS: languages, comma-separated, such as en-GB,fr, the first for the menus. Linux: one \
                    language, such as de. Windows: a display language the ISO holds, such as de-DE.
                    """))
        var language: String?

        @Option(
            help: ArgumentHelp(
                "The guest's region. Default: this Mac's.",
                discussion: """
                    macOS and Linux: a region, such as GB, or a locale, such as en_GB. Windows: region formats, such \
                    as en-DE.
                    """))
        var region: String?

        @Option(
            help: ArgumentHelp(
                "Keyboard layouts, comma-separated, the first in use. Default: this Mac's.",
                discussion: """
                    macOS: Apple's layouts, such as Dvorak or com.apple.keylayout.French. A macOS machine an agent \
                    makes gets U.S. alone. Linux: at most 4 xkeyboard-config layouts, such as fr or us(dvorak). \
                    Windows: keyboard IDs (0000040C), LANGID:KLID pairs or languages (fr).
                    """))
        var keyboard: String?

        @Option(
            name: .customLong("time-zone"),
            help: """
                An IANA time zone, such as Europe/London, or for Windows a Windows one, such as \
                "W. Europe Standard Time". Default: this Mac's.
                """)
        var timeZone: String?

        @Flag(help: "macOS: turn on Remote Login (SSH) for the account, for `osmates ssh`.")
        var remoteLogin = false

        @Option(help: "macos-xcode: the Xcode of this Mac to copy in. Default: /Applications/Xcode.app.")
        var xcode: String?

        @Flag(
            help: ArgumentHelp(
                "macos-xcode: you agree to the Xcode and Apple SDKs Agreement, which the machine's first launch of "
                    + "Xcode accepts.",
                discussion: """
                    macos-xcode copies in this Mac's Xcode, runs its first launch and downloads the iOS Simulator, \
                    for `xcodebuild test` through `osmates run --desktop`. It ends as a template and signs in to no \
                    Apple Account.
                    """))
        var agreeToXcodeLicense = false

        @Option(help: "How the clipboard meets the Mac's: off, to-guest, to-mac or both. Default: both.")
        var clipboard: SharingArgument?

        @Option(help: "Network access from the first boot: open, allowlist or blocked. Default: open.")
        var egress: EgressModeArgument?

        @Option(help: ArgumentHelp("A destination its allowlist allows; repeat for more.", valueName: "rule"))
        var allow: [String] = []

        @Option(
            help: ArgumentHelp(
                "The volume whose library the machine goes in, by name or UUID. Default: the startup volume.",
                discussion: "Another APFS volume attached to this Mac. `osmates vm volumes` lists them."))
        var volume: String?

        @Flag(
            help:
                "Go on with the interrupted creation of this name; with --iso, --ipsw or --image <path> when osmatesd needs the file again."
        )
        var resume = false

        @Flag(
            help: ArgumentHelp(
                "Start the machine once it is made.",
                discussion: """
                    It waits for a place as `osmates vm start --queue` does. A creation that ends as a template, as \
                    agent-linux and macos-xcode do, doesn't start.
                    """))
        var start = false

        @Flag(
            name: .customLong("no-window"),
            help: ArgumentHelp(
                "With --start, start the machine with its window closed.",
                discussion: "The Dock icon opens the window. The screen and input still work."))
        var noWindow = false

        @OptionGroup var output: OutputOptions<MachineDetails>

        func validate() throws {
            if !resume {
                try MachineNameArguments.check(name: name, hostName: hostName)
            }
            if scale != nil, display == nil {
                throw ValidationError("--scale goes with --display.")
            }
            if iso != nil, ipsw != nil {
                throw ValidationError("Name one installation file: --iso for Windows or --ipsw for macOS.")
            }
            let reference = try Self.reference(image)
            if checksum != nil {
                guard case .url = reference else { throw ValidationError("--checksum goes with an https --image URL.") }
                _ = try Self.checksum(checksum)
            }
            if userData != nil, [RestoreImage.catalogID, WindowsInstallation.catalogID].contains(image) {
                throw ValidationError("--user-data is for Linux machines.")
            }
            if edition != nil || productKeyStdin, image != WindowsInstallation.catalogID {
                throw ValidationError("--edition and --product-key-stdin are for Windows machines.")
            }
            if graphics3D == true, [RestoreImage.catalogID, WindowsInstallation.catalogID].contains(image) {
                throw ValidationError("--3d is for Linux machines.")
            }
            if secureBoot != nil, [RestoreImage.catalogID, WindowsInstallation.catalogID].contains(image) {
                throw ValidationError("--secure-boot and --no-secure-boot are for Linux machines.")
            }
            if image == MachineTemplate.linuxISOID, iso == nil {
                throw ValidationError("\(MachineTemplate.linuxISOID) needs --iso: the arm64 ISO to install from.")
            }
            if xcode != nil || agreeToXcodeLicense, image != MachineTemplate.macOSXcodeID {
                throw ValidationError("--xcode and --agree-to-xcode-license are for \(MachineTemplate.macOSXcodeID).")
            }
            if noWindow, !start {
                throw ValidationError("--no-window goes with --start.")
            }
            if start, resume {
                throw ValidationError(
                    "A resumed creation starts its machine as its first command asked; leave out --start.")
            }
        }

        func run() async throws {
            let service = makeService()
            let reference = try Self.reference(image)
            var imagePath: String?
            if case .path(let path) = reference {
                imagePath = path
            }
            // osmatesd reads the file through the descriptor the CLI hands it (ADR-0047).
            let media = try (iso ?? ipsw ?? imagePath).map { path in
                try HandedFiles.open(URL(filePath: (path as NSString).expandingTildeInPath))
            }
            var requested: MachineRequest?
            if !resume {
                requested = try await machineRequest(from: service, reference: reference, media: media)
            }
            // Linux from an ISO puts the ISO in the drive by its path; osmatesd reads it through its descriptor, and
            // copies it in only where Apple Virtualization cannot clone it from its volume (ADR-0204).
            if let iso, var linux = requested, linux.image == MachineTemplate.linuxISOID, let media {
                linux.disc = try HostDiscImages.chosen(
                    URL(filePath: (iso as NSString).expandingTildeInPath, relativeTo: .currentDirectory())
                        .absoluteURL.standardizedFileURL)
                linux.installationFileName = nil
                _ = try await service.inspectInstallationFile(media, for: MachineTemplate.linuxISOID)
                requested = linux
            }
            let request: JobRequest = requested.map(JobRequest.createMachine) ?? .resumeCreation(name)
            let job = try await service.startJob(request, media: media.map(HandedSource.init))
            // osmatesd holds its own descriptor now; this one would keep the file's volume from ejecting.
            try? media?.handle.close()
            guard case .machine(let machine) = try result(of: try await follow(job, in: service, quiet: output.json))
            else { return }
            if output.json {
                try output.printJSON(machine)
                return
            }
            let raised = machine.tookTheImageSize ? ", the size of its disk image" : ""
            // The machine's state once its creation ended says what became of the start it asked for (ADR-0233).
            // Commands name a machine by its host name, which needs no quotes (ADR-0235).
            let started = await CreationStartReport.read(machine.id, in: service)
            let next =
                if machine.isTemplate {
                    "It is a template: run a program in a throwaway clone of it with `osmates run \(machine.hostName) -- "
                        + "<program>`, or make a machine from it with `osmates vm clone \(machine.hostName) <name>`."
                } else if let started {
                    started.sentence(showing: "`osmates vm info \(machine.hostName)`").description
                } else {
                    "Start it with `osmates vm start \(machine.hostName)`."
                }
            print(
                "Created \(MachineNameArguments.named(machine)): \(machine.cpuCount) CPUs, "
                    + "\(ByteCount(machine.memorySize)) memory, \(ByteCount(machine.diskSize)) disk\(raised). \(next)")
            if let xcode = machine.source?.xcode {
                print("It has \(xcode.spoken), copied from \(xcode.path), and the iOS Simulator.")
            }
            if machine.source?.windows?.timeZoneSource == .unmapped {
                print("Windows has no time zone that matches this Mac's, so the machine takes UTC.")
            }
            if let locale = machine.source?.macOSLocale {
                print(locale.summary)
            }
            if let locale = machine.source?.linuxLocale {
                print(locale.summary)
            }
            if let note = await Self.madeWithout3D(machine, requested: requested, service: service) {
                print(note)
            }
        }

        // An image whose 3D is on by default, put on Apple Virtualization on a Mac before macOS 27 (ADR-0221,
        // ADR-0223).
        static func madeWithout3D(
            _ machine: MachineDetails, requested: MachineRequest?, service: XPCVirtualMachineService
        ) async -> String? {
            guard let requested, requested.acceleratedGraphics == nil, machine.engine == .virtualization,
                machine.acceleratedGraphics != true,
                let template = try? await service.templates().first(where: { $0.id == requested.image }),
                template.acceleratedGraphics,
                let limits = try? await service.resourceLimits(of: machine.id.description),
                !limits.macOS.has(.linuxGraphicsOnVirtualization)
            else { return nil }
            return "\(HostMacOS.unavailable(.linuxGraphicsOnVirtualization)) The machine is made without it."
        }

        static func reference(_ image: String) throws -> ImageReference {
            do {
                return try ImageReference(image)
            } catch {
                throw ValidationError(MachineRequestProblem(.image, error).description)
            }
        }

        static func checksum(_ text: String?) throws -> ImageChecksum? {
            do {
                return try text.map(ImageChecksum.init(parsing:))
            } catch {
                throw ValidationError(MachineRequestProblem(.image, error).description)
            }
        }

        // The image's defaults where the options say nothing. A path or a URL makes a Linux machine from a disk image
        // (ADR-0090).
        private func machineRequest(
            from service: XPCVirtualMachineService, reference: ImageReference, media: HandedFile?
        ) async throws -> MachineRequest {
            let templateID =
                if case .catalog(let name) = reference { name } else { MachineTemplate.linuxImage.id }
            guard let template = try await service.templates().first(where: { $0.id == templateID }) else {
                throw ServiceError.unknownImage(image)
            }
            var request = MachineRequest(
                template: template, name: name, hostName: hostName, cpuCount: cpus, memorySize: memory?.bytes,
                diskSize: disk?.bytes)
            if case .url(let url) = reference {
                request.imageURL = url
            }
            request.checksum = try Self.checksum(checksum)
            if let userData {
                let path = URL(filePath: (userData as NSString).expandingTildeInPath)
                do {
                    let size = try path.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard size <= GuestUserData.largestFile else {
                        throw MachineRequestProblem.Reason.userDataTooLarge(maximum: UInt64(GuestUserData.maximumSize))
                    }
                    request.userData = try GuestUserData(Data(contentsOf: path))
                } catch let reason as MachineRequestProblem.Reason {
                    throw ValidationError("\(userData): \(MachineRequestProblem(.userData, reason).description)")
                }
            }
            request.egress = try EgressRules.policy(mode: egress, allow: allow)
            if let display {
                request.display = DisplaySpec(width: display.spec.width, height: display.spec.height, scale: scale ?? 1)
            }
            if graphics3D == true, request.display == nil {
                throw ValidationError("--3d needs a display: add --display, such as --display 1600x900.")
            }
            request.acceleratedGraphics = graphics3D
            request.secureBoot = secureBoot
            request.engine = engine?.kind
            request.volume = volume
            request.user = user
            request.authorizedKeys = try sshKeys.map { path in
                try String(contentsOf: URL(filePath: (path as NSString).expandingTildeInPath), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            request.installationFileName = media?.name
            request.password = passwordStdin ? readLine(strippingNewline: true) ?? "" : nil
            // The key never goes in argv, which other processes can read (ADR-0115).
            request.productKey = productKeyStdin ? readLine(strippingNewline: true) ?? "" : nil
            request.enablesRemoteLogin = remoteLogin
            request.clipboard = clipboard?.sharing
            request.start = start ? CreationStart(opensWindow: !noWindow) : nil
            request.windows = edition.map { WindowsChoices(edition: $0) }
            request.locale = LocaleChoices.parse(
                language: language, region: region, keyboard: keyboard, timeZone: timeZone)
            if template.setsUpXcode {
                request.xcode = XcodeRequest(
                    app: xcode.map {
                        URL(filePath: VirtualMachineCommand.Copy.absolute($0), directoryHint: .isDirectory)
                    }
                        ?? XcodeRequest.defaultApp,
                    agreesToLicense: agreeToXcodeLicense)
            }
            return request
        }
    }

    struct Import: AsyncParsableCommand, JSONCommand {
        static let alternativeFlag: String? = "check"

        static let configuration = CommandConfiguration(
            abstract: "Import a Windows, Linux or macOS machine another Mac app made, from its folder or a disk file.",
            discussion: """
                Converts the disks of a machine from another Mac app, and leaves the source unchanged. The boot disk \
                tells the system: Windows 11 for Arm, Linux for Arm or macOS. --check says what comes in and what \
                stays behind, and imports nothing.

                Prepare a Windows machine first, or BitLocker asks for its recovery key. Save the disc with \
                --preparation-disc, run Prepare for OSMates from it in the old app, and don't start the machine there \
                again. Its TPM stays behind, with Windows Hello's PIN and passkeys.

                Don't run a macOS machine in its old app while it runs here.

                An interrupted import goes on with --resume and the path again, or goes with `osmates vm delete`.

                Each app and system: https://osmates.com/docs/import-machine

                Examples:
                $ osmates vm import ~/vms/win11 --check
                $ osmates vm import ~/vms/win11 --name "Windows 11"
                """)

        @Argument(
            help: ArgumentHelp(
                "The machine's folder, or one of its disk files.",
                discussion: """
                    VMDK disks with a VMX file, .hdd folders, config.plist bundles with qcow2, RAW or ASIF disks, and \
                    folders with HardwareModel, MachineIdentifier, AuxiliaryStorage and Disk.img. A Linux boot disk \
                    has \\EFI\\BOOT\\BOOTAA64.EFI. To set a Linux disk up anew with cloud-init, use \
                    `osmates vm create <name> --image <file>` instead.
                    """))
        var path: String?

        @Option(help: "The machine's name as OSMates shows it. Default: the one in its settings, or its folder's.")
        var name: String?

        @Option(
            name: .customLong("host-name"),
            help: ArgumentHelp(
                "Its host name, for ssh and the guest: lowercase letters, digits and hyphens. Default: made from the "
                    + "name.",
                valueName: "host-name"))
        var hostName: String?

        @Flag(
            name: .customLong("new-identity"),
            help: ArgumentHelp(
                "A new identity: a system UUID for Windows, a MAC address for Linux, a machine identifier for macOS.",
                discussion: """
                    Windows then checks its activation again, and iCloud in macOS asks for your Apple Account.
                    """))
        var newIdentity = false

        @Option(
            name: .customLong("system-uuid"),
            help: ArgumentHelp(
                "Windows: the system UUID Prepare for OSMates printed.",
                discussion: "Without it, Windows keeps the one in the VMX file or config.plist."))
        var systemUUID: String?

        @Option(help: "Linux and macOS: the guest account. Default: the first one that signs in.")
        var user: String?

        @Flag(
            name: .customLong("without-other-disks"),
            help: ArgumentHelp(
                "Leave its other disks behind.", discussion: "Without it, they come in as disk 2 and on."))
        var withoutOtherDisks = false

        @Option(
            help: "The number of virtual CPUs. Default: its settings, at least 4 for macOS, within this Mac's limits.")
        var cpus: Int?

        @Option(help: "Memory, such as 8G. Default: its settings, within this Mac's limits.")
        var memory: ByteCount?

        @Flag(help: "Read the Windows or macOS account's password from standard input, for `osmates vm sign-in`.")
        var passwordStdin = false

        @Flag(help: "Read the machine and say what comes in and what stays behind, without importing it.")
        var check = false

        @Option(
            name: .customLong("preparation-disc"),
            help: ArgumentHelp(
                "Save the OSMATES preparation disc to this file.",
                discussion: """
                    Attach it to the machine in its old app. Windows: run Prepare for OSMates from it. Linux: run \
                    osmates-install from it as root, there or once the machine runs here.
                    """))
        var preparationDisc: String?

        @Option(help: "Go on with the interrupted import of this name, from the path again.")
        var resume: String?

        @OptionGroup var output: JSONOutput<MachineDetails, ImportSurvey>

        func validate() throws {
            if preparationDisc != nil {
                guard path == nil, !check, resume == nil, !output.json else {
                    throw ValidationError("--preparation-disc saves the disc and takes nothing else.")
                }
                return
            }
            guard path != nil else { throw ValidationError("Name the machine's folder or disk file.") }
            if name != nil || hostName != nil {
                try MachineNameArguments.check(name: name, hostName: hostName)
            }
            if newIdentity, systemUUID != nil {
                throw ValidationError("Give --new-identity or --system-uuid, not both.")
            }
            if let systemUUID, UUID(uuidString: systemUUID) == nil {
                throw ValidationError("\(systemUUID) is not a UUID.")
            }
        }

        func run() async throws {
            let service = makeService()
            if let preparationDisc {
                try await save(preparationDisc, with: service)
                return
            }
            guard let path else { return }
            // osmatesd reads the machine through the descriptors the CLI hands it (ADR-0117).
            let source = try HandedFiles.openSource(URL(filePath: (path as NSString).expandingTildeInPath))
            if check {
                defer { source.closeAll() }
                let survey = try await service.surveyImport(source)
                if output.json {
                    try output.printJSON(alternative: survey)
                } else {
                    print(VirtualMachineToolbox.describe(survey))
                }
                return
            }
            let request: JobRequest
            if let resume {
                request = .resumeCreation(resume)
            } else {
                var machine = MachineRequest(
                    name: name ?? "", hostName: hostName, image: MachineTemplate.importID, cpuCount: 0, memorySize: 0,
                    diskSize: 0)
                machine.cpuCount = cpus ?? 0
                machine.memorySize = memory?.bytes ?? 0
                machine.diskSize = 0
                machine.importIdentity =
                    newIdentity
                    ? .new : systemUUID.flatMap(UUID.init(uuidString:)).map(ImportIdentity.systemUUID) ?? .keep
                machine.password = passwordStdin ? readLine(strippingNewline: true) ?? "" : nil
                machine.user = user
                machine.importOtherDisks = withoutOtherDisks ? false : nil
                machine.installationFileName = source.name
                request = .createMachine(machine)
            }
            let job = try await service.startJob(request, media: source)
            // osmatesd holds its own descriptors now.
            source.closeAll()
            guard case .machine(let machine) = try result(of: try await follow(job, in: service, quiet: output.json))
            else { return }
            if output.json {
                try output.printJSON(machine)
                return
            }
            print(
                "Imported \(MachineNameArguments.named(machine)): \(machine.cpuCount) CPUs, "
                    + "\(ByteCount(machine.memorySize)) memory, \(ByteCount(machine.diskSize)) disk. Start it with "
                    + "`osmates vm start \(machine.hostName)`.")
            if let imported = machine.imported {
                let lines =
                    [imported.convertedLine] + (imported.raisedCPUCountLine.map { [$0] } ?? [])
                    + (imported.identityWarning.map { [$0] } ?? []) + LeftBehind.listed(imported.leftBehindLines)
                print(lines.joined(separator: "\n"))
            }
        }

        // The file opens here, for writing, and osmatesd writes the disc into its descriptor.
        private func save(_ path: String, with service: XPCVirtualMachineService) async throws {
            let file = (path as NSString).expandingTildeInPath
            let descriptor = Darwin.open(file, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else {
                throw ValidationError("\(path) cannot be written: \(String(cString: strerror(errno))).")
            }
            try await service.writePreparationDisc(into: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
            print(
                "Saved the preparation disc as \(path). Attach it to the machine in its app and start it. In Windows, "
                    + "open the OSMATES drive and run Prepare for OSMates; in Linux, as root: "
                    + AgentDisc.linuxInstallCommand)
        }
    }

    struct Export: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write a shut-down machine's disk into a RAW or qcow2 file.",
            discussion: """
                osmatesd writes the disk from a clone, so the machine can start again at once. The file is made new; \
                --replace writes over one that exists, which osmatesd empties only once it checked it: never a file \
                in the OSMates library. RAW skips zeros on a volume that keeps holes; qcow2 is version 3 with 64 KiB \
                clusters, which QEMU and the apps built on it read. A cancelled or failed export leaves no file it \
                made, and a file it was replacing empty. Bring the disk back with `osmates vm import <file>`, or for \
                Linux `osmates vm create <name> --image <file>`.
                """)

        @Argument(help: "The machine, shut down.")
        var machine: String

        @Argument(help: "The file to write.")
        var file: String

        enum Format: String, ExpressibleByArgument, CaseIterable {
            case raw, qcow2

            var format: DiskExportFormat {
                switch self {
                case .raw: .raw
                case .qcow2: .qcow2
                }
            }
        }

        @Option(help: "The file's format.")
        var format: Format = .raw

        @Option(help: "Which disk: 1 for the machine's own, 2 and on for the disks its import brought.")
        var disk: Int = 1

        @Flag(help: "Write over the file if it exists.")
        var replace = false

        @OptionGroup var output: OutputOptions<DiskExportResult>

        func validate() throws {
            guard DiskExportRequest.disks.contains(disk) else {
                throw ValidationError("--disk is 1 to \(DiskExportRequest.disks.upperBound).")
            }
        }

        func run() async throws {
            let service = makeService()
            let url = URL(filePath: (file as NSString).expandingTildeInPath)
            // Before the file is made: a Control-C from here on cancels the job and the file goes.
            let interrupt = JobInterrupt(service)
            defer { interrupt.end() }
            let opened: (file: HandedFile, created: Bool)
            do {
                opened = try HandedFiles.create(url, replacing: replace)
            } catch POSIXError.EEXIST {
                throw ValidationError("\(file) exists: give --replace to write over it.")
            } catch {
                throw ValidationError("\(file) cannot be written: \(error.localizedDescription)")
            }
            let request = DiskExportRequest(machine: machine, disk: disk, format: format.format)
            do {
                let job = try await service.startJob(.exportDisk(request), media: HandedSource(opened.file))
                // osmatesd holds its own descriptor now.
                try? opened.file.handle.close()
                let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
                guard case .exported(let result) = try result(of: status) else { return }
                if output.json {
                    try output.printJSON(result)
                } else {
                    print(result.line)
                }
            } catch {
                try? opened.file.handle.close()
                if opened.created {
                    try? FileManager.default.removeItem(at: url)
                }
                throw error
            }
        }
    }

    struct Clone: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a new machine from another, or from one of its snapshots, without copying its disk.",
            usage: "osmates vm clone [<source>] <name> [<options>]",
            discussion: """
                The clone gets a new name, MAC address and identity. A running source is cloned as it is now, and \
                keeps running.

                With the name alone, the clone is of the template for agents. The first clone that needs the template \
                makes it, a minute or two more.

                --ephemeral and --owner-pid together make a machine for the life of a shell. The clone gets none of \
                the source's port forwards.

                --preset agent-sandbox makes an ephemeral clone for an agent to work in, on a copy of a folder. Start \
                it, then run `osmates workspace push`. Its stop takes the workspace's diff.

                Clones, templates and sandboxes: https://osmates.com/docs/clone

                Examples:
                $ osmates vm clone dev "Dev Test"
                $ osmates vm clone dev scratch --ephemeral --owner-pid $$
                $ osmates vm clone dev sandbox --preset agent-sandbox
                """)

        // With one argument it is the clone's name, and the source is the template for agents.
        @Argument(
            help: ArgumentHelp(
                "The machine to clone; the template for agents when only the name is given.",
                discussion: """
                    A running machine is held while its disk is copied, longer when `osmates vm info` says its disk \
                    image is in many pieces. A clone of a template is a machine like any other.
                    """))
        var source: String

        @Argument(help: "The clone's name as OSMates shows it.")
        var name: String?

        @Option(
            name: .customLong("host-name"),
            help: ArgumentHelp(
                "Its host name, for ssh and the guest: lowercase letters, digits and hyphens. Default: made from the "
                    + "name.",
                valueName: "host-name"))
        var hostName: String?

        var sourceMachine: String? { name == nil ? nil : source }
        var cloneName: String { name ?? source }

        func validate() throws {
            try MachineNameArguments.check(name: cloneName, hostName: hostName)
            guard sourceMachine != nil || snapshot == nil else {
                throw ValidationError("--snapshot goes with a source.")
            }
            // The template for agents is Linux.
            guard sourceMachine != nil || !keepsIdentifier else {
                throw ValidationError("--keep-identifier goes with a macOS source.")
            }
        }

        @Option(help: "A snapshot of the source to clone instead of its current state.")
        var snapshot: String?

        @Flag(help: "Delete the clone once it stops.")
        var ephemeral = false

        @Flag(
            name: .customLong("keep-identifier"),
            help: ArgumentHelp(
                "Keep a macOS source's machine identifier, so Xcode's provisioning UDID stays the same.",
                discussion: "Only one machine with that identifier runs at a time."))
        var keepsIdentifier = false

        @Option(name: .customLong("owner-pid"), help: "Stop the clone once this process exits.")
        var owner: Int32?

        @Option(help: "How the clipboard meets the Mac's: off, to-guest, to-mac or both. Default: the source's.")
        var clipboard: SharingArgument?

        @Option(
            help: ArgumentHelp(
                "Settings the clone takes together: agent-sandbox.",
                discussion: """
                    agent-sandbox makes an ephemeral clone with no shares and the clipboard off. A Windows or macOS \
                    clone also has drag and drop off, and keeps its screen on and unlocked while idle. Its network is \
                    never open. The clone of an open source reaches package registries, GitHub and AI model APIs. The \
                    clone of a limited source keeps its rules, minus those that reach this Mac or a local network. \
                    --egress and --allow set others. The clipboard, drag and drop, shares and network can't be opened \
                    later.
                    """))
        var preset: PresetArgument?

        @Option(help: "The clone's network access: open, allowlist or blocked. Default: the source's.")
        var egress: EgressModeArgument?

        @Option(help: ArgumentHelp("A destination the clone's allowlist allows; repeat for more.", valueName: "rule"))
        var allow: [String] = []

        @Flag(help: Snapshots.forceHelp)
        var force = false

        @OptionGroup var output: OutputOptions<MachineDetails>

        func run() async throws {
            let service = makeService()
            let request = CloneRequest(
                source: sourceMachine, snapshot: snapshot, name: cloneName, hostName: hostName, isEphemeral: ephemeral,
                ownerProcess: owner,
                clipboard: clipboard?.sharing, preset: preset?.preset,
                egress: try EgressRules.policy(mode: egress, allow: allow), keepsIdentifier: keepsIdentifier,
                force: force)
            let clone: MachineDetails
            if sourceMachine != nil {
                clone = try await service.cloneMachine(request)
            } else {
                // The template for agents may be made first, which is a job's (ADR-0162).
                let job = try await service.startJob(.cloneMachine(request))
                guard case .machine(let made) = try result(of: try await follow(job, in: service, quiet: output.json))
                else { throw CommandLineFailure.explained(Explanation(problem: "Job \(job.id) made no machine.")) }
                clone = made
            }
            let sourceName = clone.origin?.name ?? source
            let sourceInfo = try? await service.info(of: clone.origin?.machine.description ?? source)
            let forwards = sourceInfo?.configuration?.forwards
            if output.json {
                try output.printJSON(clone)
                return
            }
            let kept = clone.origin?.keptIdentifier == true ? ", keeping its machine identifier" : ""
            print(
                "Cloned \(sourceName) as \(MachineNameArguments.named(clone))\(kept). Start it with "
                    + "`osmates vm start \(clone.hostName)`.")
            if let note = MacICloud.cloneNote(clone, forAgent: false) {
                print(note)
            }
            if clone.operatingSystem == .windows {
                print(VirtualMachineToolbox.windowsCloneLicense)
            }
            if let forwards, !forwards.isEmpty {
                print(
                    "Forwards are not cloned: a Mac port serves one machine at a time. Give the clone its own with "
                        + "`osmates vm set \(clone.hostName) --forward`.")
            }
            if let preset = clone.preset {
                print(VirtualMachineToolbox.describe(preset, of: clone))
                print("Network access: \(clone.egressPolicy).")
                let leftOut = VirtualMachineToolbox.sandboxLeftOut(
                    clone, source: sourceInfo?.egress?.policy ?? .open)
                if !leftOut.isEmpty {
                    print(
                        VirtualMachineToolbox.describe(leftOut: leftOut, of: sourceName) + " Add one back with "
                            + "`osmates vm egress \(clone.hostName) --allow <rule>`.")
                }
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete a stopped machine and its disk, or stop and delete a creation.",
            discussion: """
                A machine that is shutting down is deleted once it has stopped, and turned off after 2 minutes and \
                50 seconds. A creation's installation is turned off at once, and the delete returns once its process \
                has quit.
                """)

        @Argument(help: "The machine's or the creation's name, host name or identifier.")
        var machine: String

        func run() async throws {
            try await makeService().deleteMachine(named: machine)
            print("Deleted \(machine).")
        }
    }

    struct Compact: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract:
                "Rewrite a stopped machine's disk image in fewer pieces, so snapshots and clones pause it for less time.",
            discussion: """
                `vm info` says when a disk is in many pieces. It waits for a machine that `vm stop` is shutting down, \
                so `osmates vm stop dev && osmates vm compact dev` works. The machine keeps its identity, snapshots \
                and clones, which keep the old blocks until they are deleted. It needs room for the disk's data while \
                it works, and takes minutes for a disk of tens of GB; Control-C cancels it and keeps the disk as it \
                was. The copy takes the pieces the free space comes in: with less than 20 GiB left after it, the disk \
                may stay fragmented, and the command says so before it starts.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @OptionGroup var output: OutputOptions<DiskCompaction>

        func run() async throws {
            let service = makeService()
            if (try? await service.info(of: machine))?.status.state == .stopping {
                printError("Waiting for \(machine) to shut down.")
                while (try? await service.info(of: machine))?.status.state == .stopping {
                    try await Task.sleep(for: .seconds(1))
                }
            }
            if let disk = try? await service.info(of: machine).disk, disk.compactionMayStayFragmented,
                let left = disk.roomAfterCompaction
            {
                printError(
                    "Only \(left.formatted(.byteCount(style: .file))) would stay free after the copy. How few pieces "
                        + "the disk ends in depends on the free space, so it may stay fragmented.")
            }
            let job = try await service.startJob(.compactDisk(machine: machine))
            guard
                case .compaction(let compaction) = try result(
                    of: try await follow(job, in: service, quiet: output.json))
            else { return }
            if output.json {
                try output.printJSON(compaction)
                return
            }
            let pieces = { (count: Int) in count.formatted(.number.locale(Locale(identifier: "en_US"))) }
            print(
                "Compacted the disk of \(machine) in \(compaction.elapsed.wholeSeconds) s: \(pieces(compaction.extentsBefore)) "
                    + "pieces before, \(pieces(compaction.extentsAfter)) after, "
                    + "\(compaction.bytesWritten.formatted(.byteCount(style: .file))) written.")
        }
    }

    struct Images: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the images machines can be created from, with their defaults.")

        @OptionGroup var output: OutputOptions<[MachineTemplate]>

        func run() async throws {
            let service = makeService()
            let templates = try await service.templates()
            if output.json {
                try output.printJSON(templates)
                return
            }
            let latest = try? await service.latestRestoreImage()
            let column = max(12, templates.map(\.id.count).max() ?? 0)
            for template in templates {
                let title =
                    switch template.source {
                    case .cloudImage where template.becomesTemplate:
                        "\(template.title): a template without a desktop, which `osmates run` and `vm clone` take "
                            + "when they name no machine and make the first time"
                    case .cloudImage:
                        template.desktopTitle.map {
                            "\(template.title): \($0), signed in by itself, set up in the creation"
                        }
                            ?? template.title
                    case .diskImage:
                        "Linux from an arm64 disk image that --image names: a file, or an https URL with --checksum"
                    case .restoreImage where template.setsUpXcode:
                        "\(template.title): the newest macOS with this Mac's Xcode and the iOS Simulator, signed in by "
                            + "itself; it ends as a template and needs --agree-to-xcode-license"
                    case .restoreImage:
                        "The newest macOS this Mac runs" + (latest.map { ", \($0.version) (\($0.build))" } ?? "")
                            + ", or the IPSW that --ipsw names"
                    case .installationMedia:
                        "\(template.title), from the ISO image that --iso names, which Microsoft offers at "
                            + OSMatesLink.windowsArm64Download.url.absoluteString
                    case .otherApp:
                        "\(template.title), with `osmates vm import`"
                    case .installerDisc:
                        "Linux from the arm64 ISO that --iso names, which you install in the machine's window"
                    }
                let defaults = template.defaults
                let display = template.display.map { ", a \($0.width)x\($0.height) display" } ?? ""
                print(
                    "\(template.id.padding(toLength: column, withPad: " ", startingAt: 0))  \(title). "
                        + "\(defaults.cpuCount) CPUs, \(ByteCount(defaults.memorySize)) memory, "
                        + "\(ByteCount(defaults.diskSize)) disk\(display).\(Self.engines(of: template))")
            }
        }
    }
}

extension VirtualMachineCommand.Images {
    // A template that takes both engines names its own and the flag for the other (ADR-0223).
    static func engines(of template: MachineTemplate) -> String {
        guard let other = template.engines.dropFirst().first else { return "" }
        return " On \(template.engine.spoken); --engine \(other.rawValue) for \(other.spoken)."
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

struct EngineArgument: ExpressibleByArgument {
    let kind: VirtualMachineEngineKind

    init?(argument: String) {
        guard let kind = VirtualMachineEngineKind(rawValue: argument) else { return nil }
        self.kind = kind
    }

    static var allValueStrings: [String] { VirtualMachineEngineKind.allCases.map(\.rawValue) }
}
