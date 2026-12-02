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
                The first machine made from an image downloads the image, which can take a few minutes. A macOS \
                machine downloads Apple's newest restore image for this Mac, tens of gigabytes, unless --ipsw names \
                one, and installs it, which takes several minutes more. macOS 27 or later needs --password-stdin: the \
                first boot creates your account with it, installs the guest agent, and sets this Mac's languages, \
                region, time zone and keyboard layouts unless --language, --region, --time-zone and --keyboard say \
                otherwise, and the machine stops; one an agent makes types on U.S. An older IPSW runs Setup \
                Assistant in its window instead, which asks for those. macos-xcode is macOS with this Mac's Xcode \
                copied in, its first launch run, the iOS Simulator downloaded and an account that signs in by itself, \
                for `xcodebuild test` through `osmates run --desktop`. It ends as a template and needs OSMates Pro \
                and --agree-to-xcode-license; nothing in it signs in to an Apple Account. A Windows machine installs \
                from \
                Microsoft's Windows 11 multi-edition ISO for Arm64 that --iso names, which OSMates reads before \
                anything is copied and refuses with the reason when it cannot install it; it takes about 20 minutes \
                and needs --password-stdin for its account. The ISO decides the editions and the display language: \
                Pro by default, Home with your product key (--product-key-stdin), and Pro for Workstations, Pro \
                Education, Education and Enterprise as Pro upgraded at its first sign-in with Microsoft's setup key, \
                which activates nothing. Region formats, keyboards and the time zone follow this Mac unless \
                --region, --keyboard and --time-zone say otherwise. debian-13-desktop is Debian with an Xfce desktop \
                that signs in by itself at its screen, with no lock screen or sleep: its creation boots it once to \
                install the desktop, a few minutes and about 331 MB of packages from Debian's mirror. omarchy is \
                Omarchy, Arch Linux with Hyprland, installed from Omarchy's 6 GB ISO for Arm in a minute or two after \
                the download; it signs in by itself the same way and takes no --user-data. Both have 3D acceleration, \
                OpenGL ES 3.0 on the Mac's GPU, unless --no-3d; --3d gives it to another Linux machine with a display. \
                A machine with it can't be suspended or keep its memory in a snapshot. A Linux machine starts with \
                Secure Boot on, with Apple's default keys, when its image's boot loader is signed under Microsoft's \
                2011 UEFI CA, as Debian's and Ubuntu's are; --no-secure-boot leaves it off. Fedora 44's is signed \
                under the 2023 CA alone and starts without it. --secure-boot turns it on for any signed loader and is \
                refused for an image whose loader is not signed. A Linux machine from a cloud image runs on \
                Apple Virtualization unless --engine hypervisor puts it on the OSMates engine, which gives it the \
                Mac's battery, back and forward mouse buttons and sound, and has no Rosetta or Secure Boot; `vm info` \
                says which it has. \
                ubuntu-26.04-server-iso and fedora-44-server-iso are Ubuntu Server \
                and Fedora Server, installed from the official ISO by the distribution's own installer with no \
                question; they take no --user-data, start without Secure Boot and refuse both flags. So are \
                centos-stream-10-iso and opensuse-leap-16.0-iso, and fedora-44-workstation-iso, GNOME signed in by \
                itself; Fedora Workstation and CentOS Stream take their packages from the mirrors. linux-iso puts the \
                arm64 ISO that --iso names in the machine's DVD drive, without copying it, for you to install in its \
                window; the machine then shows how to install the guest agent. freebsd-15.1 is FreeBSD's cloud \
                image on the OSMates engine, set up at its first start with your SSH keys and no guest agent: reach \
                it with ssh and its window. A Linux machine \
                also comes from an arm64 disk image, qcow2, RAW, \
                RAW in xz or ASIF, that --image names by its path, or by its https URL with --checksum; one that boots \
                without cloud-init is told how to install the guest agent. --user-data adds your cloud-init user-data \
                to OSMates' own. A Linux machine from an image takes this Mac's language, region, time zone and \
                layouts through cloud-init unless --language, --region, --time-zone and --keyboard say otherwise; \
                user-data that sets locale, timezone or keyboard wins. Resources left out take the image's defaults (`osmates vm images`). --volume puts \
                the machine in the library on another APFS volume attached to this Mac (`osmates vm volumes`). A \
                creation that was interrupted goes on with --resume, or goes with `osmates vm delete`; Control-C stops \
                a creation and deletes what it made, but keeps what it downloaded.
                """
        )

        @Argument(help: "The machine's name: lowercase letters, digits and hyphens. It is also the guest's host name.")
        var name: String

        @Option(
            help: "An image of `osmates vm images`, the path of an arm64 disk image, or its https URL with --checksum.")
        var image = GuestImage.defaultID

        @Option(
            help:
                "With an https --image: sha256:<hex>, sha512:<hex>, a bare digest, or the https URL of a checksum file."
        )
        var checksum: String?

        @Option(
            name: .customLong("user-data"),
            help: "Linux: a cloud-init user-data file, at most 1 MiB, applied at the first boot with OSMates' own.")
        var userData: String?

        @Option(help: "Number of virtual CPUs. Defaults to the image's, 4.")
        var cpus: Int?

        @Option(help: "Memory, such as 4G or 512M. Defaults to the image's: 4G, or 8G for macOS and Windows.")
        var memory: ByteCount?

        @Option(help: "Size of the root disk, such as 32G. Defaults to the image's: 32G, or 64G for macOS and Windows.")
        var disk: ByteCount?

        @Option(help: "Give the machine a screen of this size, such as 1600x900, with a keyboard and pointer.")
        var display: DisplaySize?

        @Option(help: "With --display, 2 to draw at 200% in a window of half the points, 1 at 100%.")
        var scale: Int?

        @Flag(
            name: .customLong("3d"), inversion: .prefixedNo,
            help: "Linux with a display: draw with the Mac's GPU, OpenGL ES 3.0; on for debian-13-desktop.")
        var graphics3D: Bool?

        @Flag(
            name: .customLong("secure-boot"), inversion: .prefixedNo,
            help: "Linux: Secure Boot, on by default for a boot loader signed under Microsoft's 2011 UEFI CA.")
        var secureBoot: Bool?

        @Option(
            help: ArgumentHelp(
                "A Linux cloud image's engine: virtualization for Apple Virtualization, the default, or hypervisor "
                    + "for the OSMates engine, with the Mac's battery, back and forward buttons and sound, without "
                    + "Rosetta or Secure Boot.",
                valueName: "engine"))
        var engine: EngineArgument?

        @Option(help: "The guest account's name. Defaults to your user name.")
        var user: String?

        @Option(name: .customLong("ssh-key"), help: "A public key file that may log in over SSH; repeatable.")
        var sshKeys: [String] = []

        @Option(help: "macOS: a restore image (IPSW) file to install instead of the newest one.")
        var ipsw: String?

        @Option(
            help: "Windows: Microsoft's ISO image of Windows 11 for Arm. linux-iso: the arm64 ISO you install from.")
        var iso: String?

        @Flag(help: "macOS and Windows: read the account's password from standard input.")
        var passwordStdin = false

        @Option(
            help:
                "Windows: pro (default), home, home-single-language, pro-workstations, pro-education, education or enterprise."
        )
        var edition: String?

        @Flag(
            name: .customLong("product-key-stdin"),
            help:
                "Windows: read your product key from standard input, on the line after the password with --password-stdin."
        )
        var productKeyStdin = false

        @Option(
            help:
                "macOS: languages, comma-separated, such as en-GB,fr, the first the menus'; this Mac's by default. Linux: one language, such as de; this Mac's by default. Windows: a display language the ISO holds, such as de-DE; the ISO's own by default."
        )
        var language: String?

        @Option(
            help:
                "macOS and Linux: a region, such as GB, or a locale, such as en_GB. Windows: region formats, such as en-DE. This Mac's by default."
        )
        var region: String?

        @Option(
            help:
                "Comma-separated, the first the one in use; this Mac's layouts by default. macOS: Apple's layouts, such as Dvorak or com.apple.keylayout.French. Linux: at most 4 xkeyboard-config layouts, such as fr or us(dvorak). Windows: keyboard IDs (0000040C), LANGID:KLID pairs or languages (fr)."
        )
        var keyboard: String?

        @Option(
            name: .customLong("time-zone"),
            help:
                "An IANA time zone, such as Europe/London, or for Windows a Windows one, such as \"W. Europe Standard Time\"; this Mac's by default."
        )
        var timeZone: String?

        @Flag(help: "macOS: turn on Remote Login (SSH) for the account, for `osmates ssh`.")
        var remoteLogin = false

        @Option(help: "macos-xcode: the Xcode of this Mac to copy in; /Applications/Xcode.app by default.")
        var xcode: String?

        @Flag(
            help: """
                macos-xcode: you agree to Xcode's license, the Xcode and Apple SDKs Agreement that Xcode shows, which \
                the machine's first launch of Xcode agrees to.
                """)
        var agreeToXcodeLicense = false

        @Option(
            help: """
                How the clipboard meets the Mac's: off, to-guest, to-mac or both; both by default.
                """)
        var clipboard: SharingArgument?

        @Option(help: "Its network access from its first boot: open, allowlist or blocked; open by default.")
        var egress: EgressModeArgument?

        @Option(help: ArgumentHelp("A destination its allowlist allows; repeat for more.", valueName: "rule"))
        var allow: [String] = []

        @Option(help: "The volume whose library it goes in, by name or UUID; the startup volume's by default.")
        var volume: String?

        @Flag(
            help:
                "Go on with the interrupted creation of this name; with --iso, --ipsw or --image <path> when osmatesd needs the file again."
        )
        var resume = false

        @OptionGroup var output: OutputOptions<MachineDetails>

        func validate() throws {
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
            // Linux from an ISO copies nothing: osmatesd reads the ISO through its descriptor, and the drive opens it
            // by its path at each start (ADR-0204).
            if let iso, var linux = requested, linux.image == MachineTemplate.linuxISOID, let media {
                linux.disc = try HostDiscImages.chosen(
                    URL(filePath: (iso as NSString).expandingTildeInPath, relativeTo: .currentDirectory())
                        .absoluteURL.standardizedFileURL)
                linux.installationFileName = nil
                _ = try await service.inspectInstallationFile(media, for: MachineTemplate.linuxISOID)
                try? media.handle.close()
                requested = linux
            }
            let request: JobRequest = requested.map(JobRequest.createMachine) ?? .resumeCreation(name)
            let handed = requested?.disc == nil ? media : nil
            let job = try await service.startJob(request, media: handed.map(HandedSource.init))
            // osmatesd holds its own descriptor now; this one would keep the file's volume from ejecting.
            try? media?.handle.close()
            guard case .machine(let machine) = try result(of: try await follow(job, in: service, quiet: output.json))
            else { return }
            if output.json {
                try output.printJSON(machine)
                return
            }
            let raised = machine.tookTheImageSize ? ", the size of its disk image" : ""
            let next =
                machine.isTemplate
                ? "It is a template: run a program in a throwaway clone of it with `osmates run \(machine.name) -- "
                    + "<program>`, or make a machine from it with `osmates vm clone \(machine.name) <name>`."
                : "Start it with `osmates vm start \(machine.name)`."
            print(
                "Created \(machine.name): \(machine.cpuCount) CPUs, \(ByteCount(machine.memorySize)) memory, "
                    + "\(ByteCount(machine.diskSize)) disk\(raised). \(next)")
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
            var request = MachineRequest(template: template, name: name)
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
            request.cpuCount = cpus ?? request.cpuCount
            request.memorySize = memory?.bytes ?? request.memorySize
            request.diskSize = disk?.bytes ?? request.diskSize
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
                OSMates reads VMDK disks with a VMX file, .hdd folders, config.plist bundles with qcow2, RAW or ASIF \
                disks, and folders with HardwareModel, MachineIdentifier, AuxiliaryStorage and Disk.img, and converts \
                the disks' current state; the source is not changed. Its boot disk says which system it is: Windows \
                11 for Arm, a Linux for Arm whose disk has \\EFI\\BOOT\\BOOTAA64.EFI, or macOS. Its other disks \
                come along as disk 2 and on, unless --without-other-disks.

                Windows keeps the system UUID it saw: from the VMX file or config.plist, or the one --system-uuid \
                gives, which the preparation prints. --new-identity gives it a new one, and Windows may ask to \
                activate again. Its TPM stays behind, with Windows Hello's PIN and passkeys, and BitLocker asks for \
                its recovery key unless the machine was prepared. Prepare it first: save the disc with \
                --preparation-disc, attach it to the machine in its app, run Prepare for OSMates from its OSMATES \
                drive, and do not start it there again.

                Linux keeps its MAC address, or a new one with --new-identity; it gets no cloud-init seed, so its \
                host keys, accounts and network settings stay. Its agent comes from the same disc: run osmates-install \
                from it as root in the old app first, or here once it runs. --user names its account.

                macOS keeps its machine identifier, or a new one with --new-identity, where iCloud asks for your \
                Apple Account again. Don't run it in its app while it runs here.

                For a Linux disk to set up anew with cloud-init, use `osmates vm create <name> --image <file>` \
                instead. --check says what was found, what stays behind and the preparation, and creates nothing. An \
                import that was interrupted goes on with --resume and the path again, or goes with `osmates vm delete`.
                """)

        @Argument(help: "The machine's folder, or one of its disk files.")
        var path: String?

        @Option(help: "The machine's name; by default from its settings or folder.")
        var name: String?

        @Flag(
            name: .customLong("new-identity"),
            help: "A new identity: Windows a new system UUID, Linux a new MAC address, macOS a new machine identifier.")
        var newIdentity = false

        @Option(name: .customLong("system-uuid"), help: "Windows: the system UUID Prepare for OSMates printed.")
        var systemUUID: String?

        @Option(help: "Linux and macOS: its account in the guest; by default the first one that signs in.")
        var user: String?

        @Flag(name: .customLong("without-other-disks"), help: "Leave its other disks behind.")
        var withoutOtherDisks = false

        @Option(help: "Number of virtual CPUs; by default its settings', within this Mac's.")
        var cpus: Int?

        @Option(help: "Memory, such as 8G; by default its settings', within this Mac's.")
        var memory: ByteCount?

        @Flag(help: "Read the Windows or macOS account's password from standard input, for `osmates vm sign-in`.")
        var passwordStdin = false

        @Flag(help: "Read the machine and say what comes in and what stays behind, without importing it.")
        var check = false

        @Option(name: .customLong("preparation-disc"), help: "Save the OSMATES preparation disc to this file.")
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
                    name: name ?? "", image: MachineTemplate.importID, cpuCount: 0, memorySize: 0, diskSize: 0)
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
                "Imported \(machine.name): \(machine.cpuCount) CPUs, \(ByteCount(machine.memorySize)) memory, "
                    + "\(ByteCount(machine.diskSize)) disk. Start it with `osmates vm start \(machine.name)`.")
            if let imported = machine.imported {
                let lines =
                    [imported.convertedLine] + (imported.identityWarning.map { [$0] } ?? [])
                    + LeftBehind.listed(imported.leftBehindLines)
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
                osmatesd writes the disk from a clone, so the machine may start again at once. The file is made new; \
                --replace writes over one that exists, which osmatesd empties only once it checked it: never a file \
                in OSMates' library. RAW skips zeros on a volume that keeps holes; qcow2 is version 3 with 64 KiB \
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

        @Option(help: "raw or qcow2; raw by default.")
        var format: Format = .raw

        @Option(help: "Which disk: 1, the machine's own, by default; 2 and on, the disks its import brought.")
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
                The clone gets a new name and MAC address, and a new identity unless --keep-identifier keeps a macOS \
                source's machine identifier. A running machine is cloned as it is now and keeps running; it is held \
                while its disk is copied, longer when `vm info` says its disk image is in many pieces. --ephemeral \
                deletes the clone once it stops; --owner-pid stops it once that process exits, so `--ephemeral \
                --owner-pid $$` makes a machine for the life of a shell. A clone of a template (`osmates template`) \
                is a machine like any other, and the template stays as it is. The clone has none of the source's \
                forwards of the Mac's ports: a port serves one machine at a time. --preset \
                agent-sandbox makes an ephemeral clone with no shares and the clipboard off, for an agent to work in \
                on a copy of a folder: start it, then `osmates workspace push`; its stop takes the workspace's diff. \
                Its network is never open: an open source's clone reaches package registries, GitHub and AI model \
                APIs, a limited one's keeps the source's mode and rules but those that reach this Mac or a local \
                network, which `osmates vm egress --allow` adds back; --egress and --allow set another. Its \
                clipboard, shares and network can't be opened later. Its Windows or macOS guest keeps its screen on \
                and unlocked while idle. A macOS clone says when iCloud in it may ask for your Apple Account again. \
                --keep-identifier gives a macOS clone its source's machine identifier, so that Xcode's provisioning \
                UDID stays the same; only one machine with that identifier runs at a time. With the name alone the \
                clone is of the template for agents, which `osmates run` without a machine uses too; the first clone \
                that needs it makes it, a minute or two more.
                """)

        // With one argument it is the clone's name, and the source is the template for agents.
        @Argument(help: "The machine to clone; the template for agents when only the name is given.")
        var source: String

        @Argument(help: "The clone's name: lowercase letters, digits and hyphens.")
        var name: String?

        var sourceMachine: String? { name == nil ? nil : source }
        var cloneName: String { name ?? source }

        func validate() throws {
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
            help: "Keep a macOS source's machine identifier, so Xcode's provisioning UDID stays the same.")
        var keepsIdentifier = false

        @Option(name: .customLong("owner-pid"), help: "Stop the clone once this process exits.")
        var owner: Int32?

        @Option(help: "How the clipboard meets the Mac's: off, to-guest, to-mac or both; the source's by default.")
        var clipboard: SharingArgument?

        @Option(help: "Settings the clone takes together: agent-sandbox.")
        var preset: PresetArgument?

        @Option(help: "The clone's network access: open, allowlist or blocked; the source's by default.")
        var egress: EgressModeArgument?

        @Option(help: ArgumentHelp("A destination the clone's allowlist allows; repeat for more.", valueName: "rule"))
        var allow: [String] = []

        @OptionGroup var output: OutputOptions<MachineDetails>

        func run() async throws {
            let service = makeService()
            let request = CloneRequest(
                source: sourceMachine, snapshot: snapshot, name: cloneName, isEphemeral: ephemeral, ownerProcess: owner,
                clipboard: clipboard?.sharing, preset: preset?.preset,
                egress: try EgressRules.policy(mode: egress, allow: allow), keepsIdentifier: keepsIdentifier)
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
            let sourceInfo = try? await service.info(of: sourceName)
            let forwards = sourceInfo?.configuration?.forwards
            if output.json {
                try output.printJSON(clone)
                return
            }
            let kept = clone.origin?.keptIdentifier == true ? ", keeping its machine identifier" : ""
            print("Cloned \(sourceName) as \(clone.name)\(kept). Start it with `osmates vm start \(clone.name)`.")
            if let note = MacICloud.cloneNote(clone, forAgent: false) {
                print(note)
            }
            if clone.operatingSystem == .windows {
                print(VirtualMachineToolbox.windowsCloneLicense)
            }
            if let forwards, !forwards.isEmpty {
                print(
                    "Forwards are not cloned: a Mac port serves one machine at a time. Give the clone its own with "
                        + "`osmates vm set \(clone.name) --forward`.")
            }
            if let preset = clone.preset {
                print(VirtualMachineToolbox.describe(preset, of: clone))
                print("Network access: \(clone.egressPolicy).")
                let leftOut = VirtualMachineToolbox.sandboxLeftOut(
                    clone, source: sourceInfo?.egress?.policy ?? .open)
                if !leftOut.isEmpty {
                    print(
                        VirtualMachineToolbox.describe(leftOut: leftOut, of: sourceName) + " Add one back with "
                            + "`osmates vm egress \(clone.name) --allow <rule>`.")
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

        @Argument(help: "The machine's or the creation's name or identifier.")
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
                `vm info` says when a disk is in many pieces. The machine keeps its identity, snapshots and clones, \
                which keep the old blocks until they are deleted. It needs room for the disk's data while it works, \
                and takes minutes for a disk of tens of GB; Control-C cancels it and keeps the disk as it was. The \
                copy takes the pieces the free space comes in: with less than 20 GiB left after it, the disk may stay \
                fragmented, and the command says so before it starts.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @OptionGroup var output: OutputOptions<DiskCompaction>

        func run() async throws {
            let service = makeService()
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
                        + "\(ByteCount(defaults.diskSize)) disk\(display).")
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

struct EngineArgument: ExpressibleByArgument {
    let kind: VirtualMachineEngineKind

    init?(argument: String) {
        guard let kind = VirtualMachineEngineKind(rawValue: argument) else { return nil }
        self.kind = kind
    }

    static var allValueStrings: [String] { VirtualMachineEngineKind.allCases.map(\.rawValue) }
}
