import Foundation
import OSMatesDomain
import Testing

@Suite struct MachineConfigurationTests {
    let mac = MACAddress("02:05:a7:de:00:01")!

    func configuration(
        name: String = "dev", system: GuestOperatingSystem = .linux, diskSize: UInt64 = 16 << 30
    ) -> MachineConfiguration {
        MachineConfiguration(
            id: VirtualMachineID(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!),
            name: name,
            operatingSystem: system,
            cpuCount: 4,
            memorySize: 4 << 30,
            diskSize: diskSize,
            network: .nat(macAddress: mac),
            source: ImageSource(image: "debian-13", digest: "sha512:abc"),
            account: GuestAccount(user: "me"),
            createdAt: Date(timeIntervalSince1970: 1_791_400_000)
        )
    }

    // ADR-0152: every library machine has one DVD drive on either engine, and config.json names its disc only when
    // there is one; a macOS creation's runs have none.
    @Test(arguments: GuestOperatingSystem.allCases)
    func everyLibraryMachineHasOneDrive(system: GuestOperatingSystem) throws {
        var machine = configuration(system: system)
        let bundle = MachineBundle(library: URL(filePath: "/Machines"), id: machine.id)
        #expect(machine.spec(in: bundle).discDrives == [DiscDrive()])
        #expect(!String(decoding: try machine.encoded(), as: UTF8.self).contains("\"disc\""))
        let disc = URL(filePath: "/Users/me/x.iso")
        machine.disc = disc
        #expect(machine.spec(in: bundle).discDrives == [DiscDrive(disc: disc)])
        let decoded = try MachineConfiguration.decode(try machine.encoded())
        #expect(decoded.disc == disc)
        #expect(bundle.discs == bundle.url.appending(path: "discs", directoryHint: .isDirectory))
    }

    // Only osmatesd sets the creator, for an agent's creation or clone; every account OSMates makes is an administrator.
    @Test func keepsTheCreatorAndTheAdministrator() throws {
        var machine = configuration()
        machine.creator = "identifier \"com.anthropic.claude-code\""

        let decoded = try MachineConfiguration.decode(try machine.encoded())

        #expect(decoded.creator == machine.creator)
        #expect(decoded.account.isAdministrator)
        #expect(configuration().creator == nil)
    }

    // An optional field: a configuration without forwards keeps its bytes, and an empty list is never written
    // (ADR-0084).
    @Test func writesForwardsOnlyWhenThereAreSome() throws {
        var machine = configuration()
        let bytes = try machine.encoded()
        #expect(!String(decoding: bytes, as: UTF8.self).contains("forwards"))
        #expect(try MachineConfiguration.decode(bytes).encoded() == bytes)
        #expect(try MachineConfiguration.decode(bytes).forwards == nil)

        let web = PortForward(hostPort: 8080, guestPort: 80)
        MachineSettingChange.forward(web).apply(to: &machine)
        let decoded = try MachineConfiguration.decode(try machine.encoded())
        #expect(decoded.forwards == [web])
        #expect(decoded.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id)).forwards == [web])

        MachineSettingChange.unforward(web.key).apply(to: &machine)
        #expect(machine.forwards == nil)
        #expect(try machine.encoded() == bytes)
    }

    @Test func refusesForwardsTheRulesRefuse() throws {
        var machine = configuration()
        machine.forwards = [PortForward(hostPort: 80, guestPort: 80)]
        #expect(throws: VirtualMachineSpecError.invalidForwards(.privilegedPort(80))) { try machine.validate() }
    }

    @Test func keepsClipboardSharing() throws {
        var machine = configuration(system: .windows)
        machine.clipboard = .toGuest

        let decoded = try MachineConfiguration.decode(try machine.encoded())

        #expect(decoded.clipboard == .toGuest)
        #expect(
            decoded.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id)).clipboard == .toGuest)
        machine.operatingSystem = .linux
        machine.processor = nil
        try machine.validate()
        machine.operatingSystem = .macOS
        machine.display = DisplaySpec(width: 1920, height: 1200)
        try machine.validate()
    }

    // An optional field, not compatibility decoding: unset means the system's own style (ADR-0054).
    @Test func decodesAConfigurationWithoutShortcuts() throws {
        var machine = configuration(system: .windows)
        var object = try #require(JSONSerialization.jsonObject(with: try machine.encoded()) as? [String: Any])
        #expect(object["shortcuts"] == nil, "nothing writes it until it is set")
        object["clipboard"] = "both"
        let decoded = try MachineConfiguration.decode(try JSONSerialization.data(withJSONObject: object))
        #expect(decoded.shortcuts == nil)
        #expect(ShortcutProfile.effective(decoded.shortcuts, for: decoded.operatingSystem) == .mac)

        machine.shortcuts = .pc
        #expect(try MachineConfiguration.decode(try machine.encoded()).shortcuts == .pc)
    }

    @Test func writesRecordingOnlyOnceSet() throws {
        var machine = configuration()
        let object = try #require(JSONSerialization.jsonObject(with: try machine.encoded()) as? [String: Any])
        #expect(object["recording"] == nil, "nothing writes it until it is set")
        #expect(try MachineConfiguration.decode(try JSONSerialization.data(withJSONObject: object)).recording == nil)
        machine.recording = .on
        #expect(try MachineConfiguration.decode(try machine.encoded()).recording == .on)
    }

    // The worker types a password on the keyboard Windows was installed with first, when the agent cannot tell.
    @Test func aWindowsMachineNamesTheKeyboardItWasInstalledWith() {
        var machine = configuration(system: .windows)
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: machine.id)
        #expect(machine.spec(in: bundle).guestKeyboards == nil)
        machine.source = ImageSource(
            image: "windows",
            windows: WindowsSetup(
                imageIndex: 6, imageEditionID: "Professional", edition: "Professional", language: "fr-FR",
                region: "fr-FR", keyboards: ["040C:0000040C", "040C:00000409"], timeZone: "Romance Standard Time"))
        #expect(machine.spec(in: bundle).guestKeyboards == ["0000040C"])
    }

    // The worker reads the layouts a macOS set-up chose, at the login window and without an answer (ADR-0125).
    @Test func aMacOSMachineNamesTheLayoutsItsSetUpChose() {
        var machine = configuration(system: .macOS)
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: machine.id)
        #expect(machine.spec(in: bundle).guestKeyboards == nil)
        machine.source = ImageSource(
            image: "macos",
            macOSLocale: MacOSLocale(
                languages: ["fr-FR"], region: "FR", timeZone: "Europe/Paris",
                keyboardLayouts: ["com.apple.keylayout.French", "com.apple.keylayout.ABC"], systemLanguage: "fr"))
        #expect(
            machine.spec(in: bundle).guestKeyboards == ["com.apple.keylayout.French", "com.apple.keylayout.ABC"])
        // A layout the guest lacked was never selected: it stays on provisioning's U.S. or ABC.
        machine.source?.macOSLocale?.notSet = MacOSLocale.NotSet(keyboardLayouts: ["com.apple.keylayout.French"])
        #expect(machine.spec(in: bundle).guestKeyboards == ["com.apple.keylayout.ABC"])
    }

    // A library image's cloud-init sets the layouts; a disk image may lack cloud-init, so they count once its agent
    // has answered (ADR-0165).
    @Test func aLinuxMachineNamesTheLayoutsItsCloudInitWasGiven() {
        let given = LinuxLocale(locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["de", "us"])
        var machine = configuration()
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: machine.id)
        machine.source?.linuxLocale = given
        #expect(machine.spec(in: bundle).guestKeyboards == ["de", "us"])
        #expect(machine.spec(in: bundle).guestKeyboardsUnconfirmed == nil)

        machine.source = ImageSource(image: MachineTemplate.linuxImage.id, format: .qcow2, linuxLocale: given)
        #expect(machine.spec(in: bundle).guestKeyboards == ["de", "us"])
        #expect(machine.spec(in: bundle).guestKeyboardsUnconfirmed == true)
        machine.firstAgentAnswer = Date(timeIntervalSince1970: 1_791_400_100)
        #expect(machine.spec(in: bundle).guestKeyboardsUnconfirmed == nil)
    }

    @Test func runsWindowsOnItsOwnFirmwareWithATPM() throws {
        var machine = configuration(system: .windows)
        machine.network = nil
        machine.display = DisplaySpec(width: 1280, height: 800)
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: machine.id)

        let spec = machine.spec(in: bundle)

        #expect(
            spec.boot
                == .firmware(
                    FirmwareBoot(
                        code: bundle.url.appending(path: "firmware.fd"),
                        variables: bundle.url.appending(path: "nvram.bin"),
                        tpmState: bundle.url.appending(path: "tpm", directoryHint: .isDirectory),
                        realTimeClock: bundle.url.appending(path: "clock"), processor: .standard)))
        #expect(bundle.realTimeClock.lastPathComponent == "clock")
        #expect(spec.disks == [DiskSpec(image: bundle.rootDisk)])
        #expect(spec.serialConsoleLog == bundle.serialLog)
        #expect(spec.guestSystem == .windows)
        try spec.validate()
    }

    // Virtualization.framework's NVMe controller is its generic platform's only (ADR-0147 point 2).
    @Test func nvmeOnlyOnTheGenericPlatform() throws {
        var linux = configuration()
        linux.diskBus = .nvme
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: linux.id)
        let spec = linux.spec(in: bundle)
        #expect(spec.disks.first?.bus == .nvme)
        try spec.validate()
        for system in [GuestOperatingSystem.macOS, .windows] {
            var machine = configuration(system: system)
            machine.network = system == .windows ? nil : machine.network
            machine.display = DisplaySpec(width: 1920, height: 1200)
            var other = machine.spec(in: bundle)
            try other.validate()
            other.disks[0].bus = .nvme
            #expect(throws: VirtualMachineSpecError.nvmeNotHere) { try other.validate() }
        }
    }

    // disk-2.img and on, in order, at most 15, each a disk's size from a named source; a bus only for Linux
    // (ADR-0147 point 7).
    @Test func dataDisksAreNamedInOrderAndBounded() throws {
        var machine = configuration()
        machine.dataDisks = [
            DataDisk(file: "disk-2.img", size: 1 << 30, from: "data.vmdk"),
            DataDisk(file: "disk-3.img", size: 1 << 30, from: "logs.vmdk"),
        ]
        try machine.validate()
        var refused: [MachineConfiguration] = []
        var outOfOrder = machine
        outOfOrder.dataDisks?.reverse()
        refused.append(outOfOrder)
        var oddSize = machine
        oddSize.dataDisks?[0].size = 1000
        refused.append(oddSize)
        var tooLarge = machine
        tooLarge.dataDisks?[0].size = MachineConfiguration.maximumDiskSize + 512
        refused.append(tooLarge)
        var unnamed = machine
        unnamed.dataDisks?[0].from = ""
        refused.append(unnamed)
        var tooMany = machine
        tooMany.dataDisks = (2...17).map {
            DataDisk(file: MachineBundle.dataDiskName($0), size: 1 << 30, from: "disk\($0).vmdk")
        }
        refused.append(tooMany)
        var windows = configuration(system: .windows)
        windows.network = nil
        windows.display = DisplaySpec(width: 1280, height: 800)
        try windows.validate()
        windows.diskBus = .nvme
        refused.append(windows)
        for refusal in refused {
            #expect(throws: MachineConfigurationError.invalidDataDisks) { try refusal.validate() }
        }
    }

    @Test func runsMacOSFromItsHardwareModelAndAuxiliaryStorage() throws {
        var machine = configuration()
        machine.operatingSystem = .macOS
        machine.display = DisplaySpec(width: 1920, height: 1200)
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: machine.id)

        let spec = machine.spec(in: bundle)

        #expect(
            spec.boot
                == .macOS(
                    MacOSBoot(
                        hardwareModel: bundle.url.appending(path: "hardware-model.bin"),
                        auxiliaryStorage: bundle.url.appending(path: "auxiliary-storage.bin"))))
        #expect(spec.disks == [DiskSpec(image: bundle.rootDisk)])
        #expect(spec.serialConsoleLog == nil)
        #expect(spec.guestSystem == .macOS)
        try spec.validate()
        machine.display = nil
        #expect(throws: VirtualMachineSpecError.noDisplay) { try machine.spec(in: bundle).validate() }
    }

    @Test(arguments: [GuestOperatingSystem.linux, .macOS, .windows])
    func theEngineIsTheOneItsBootRunsOn(system: GuestOperatingSystem) {
        var machine = configuration()
        machine.operatingSystem = system
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: machine.id)
        #expect(machine.engine == machine.spec(in: bundle).boot.engine)
    }

    @Test func provisioningFollowsTheFrameworksRules() {
        #expect(throws: VirtualMachineSpecError.self) {
            try GuestProvisioning(fullName: "Jane", user: "me", password: "abc").validate()
        }
        #expect(throws: VirtualMachineSpecError.self) {
            try GuestProvisioning(fullName: "Root", user: "root", password: "secret").validate()
        }
        #expect(throws: Never.self) { try GuestProvisioning(fullName: "Jane", user: "me", password: "abcd").validate() }
        // The set-up hands the password to sudo as one line (ADR-0080).
        #expect(throws: VirtualMachineSpecError.self) {
            try GuestProvisioning(fullName: "Jane", user: "me", password: "ab\ncd").validate()
        }
    }

    @Test func roundTripsThroughItsFileFormat() throws {
        let original = configuration()
        #expect(try MachineConfiguration.decode(original.encoded()) == original)
    }

    // The display rule of ADR-0044 applies through the machine's spec, with its engine and system; a Linux machine on
    // Virtualization.framework takes scale 2 in whole points (ADR-0157).
    @Test func scaleTwoForWindowsMacOSAndLinux() throws {
        var machine = configuration()
        machine.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        try machine.validate()
        machine.display = DisplaySpec(width: 2880, height: 1801, scale: 2)
        let limits = DisplaySpec.limits(engine: .virtualization, system: .linux, scale: 2)
        #expect(
            throws: VirtualMachineSpecError.invalidDisplay(.unsupportedSize(width: 2880, height: 1801, limits: limits))
        ) { try machine.validate() }
        machine.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.network = nil
        try machine.validate()
    }

    @Test func windowsDisplaysNeedTheEffectiveFloor() throws {
        var machine = configuration(system: .windows)
        machine.display = DisplaySpec(width: 2048, height: 1440, scale: 2)
        try machine.validate()
        machine.display = DisplaySpec(width: 1920, height: 1200, scale: 2)
        #expect(throws: VirtualMachineSpecError.self) { try machine.validate() }
        machine.display = DisplaySpec(width: 1024, height: 720)
        try machine.validate()
    }

    @Test func engineDisplaysFollowTheEngineRule() throws {
        var machine = configuration(system: .windows)
        machine.display = DisplaySpec(width: 1601, height: 1000)
        #expect(throws: VirtualMachineSpecError.self) { try machine.validate() }
        machine.display = DisplaySpec(width: 4092, height: 2160)
        #expect(throws: VirtualMachineSpecError.self) { try machine.validate() }
        machine.display = DisplaySpec(width: 6016, height: 3384)
        #expect(throws: VirtualMachineSpecError.self, "past viogpudo's 64 MiB") { try machine.validate() }
        machine.display = DisplaySpec(width: 5120, height: 2880)
        try machine.validate()
        // A Linux machine runs on Virtualization.framework, whose virtio GPU gives the guest no EDID, so its widths
        // go in steps of 8 (ADR-0136); a macOS display takes any size of its range.
        var linux = configuration()
        linux.display = DisplaySpec(width: 1601, height: 1000)
        #expect(throws: VirtualMachineSpecError.self) { try linux.validate() }
        linux.display = DisplaySpec(width: 1600, height: 1001)
        try linux.validate()
    }

    @Test func displayWithScaleRoundTrips() throws {
        var machine = configuration(system: .windows)
        machine.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        let decoded = try MachineConfiguration.decode(machine.encoded())
        #expect(decoded.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(String(decoding: try machine.encoded(), as: UTF8.self).contains(#""scale" : 2"#))
    }

    @Test func writesTheVersionAndISO8601Dates() throws {
        let text = String(decoding: try configuration().encoded(), as: UTF8.self)
        #expect(text.contains(#""version" : 2"#))
        #expect(text.contains(#""createdAt" : "2026-10-07T"#))
    }

    @Test func refusesANewerVersion() throws {
        var json = try JSONSerialization.jsonObject(with: configuration().encoded()) as! [String: Any]
        json["version"] = MachineConfiguration.currentVersion + 1
        json["fieldFromTheFuture"] = true
        let data = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: MachineConfigurationError.newerVersion(MachineConfiguration.currentVersion + 1)) {
            try MachineConfiguration.decode(data)
        }
    }

    @Test func reportsUnreadableFiles() {
        #expect(throws: MachineConfigurationError.self) { try MachineConfiguration.decode(Data("{}".utf8)) }
        #expect(throws: MachineConfigurationError.self) { try MachineConfiguration.decode(Data("not json".utf8)) }
    }

    @Test func runsFromTheFilesOfItsBundle() throws {
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: configuration().id)
        let spec = configuration().spec(in: bundle)
        #expect(bundle.url.path == "/Library/Machines/6F9619FF-8B86-D011-B42D-00C04FC964FF.osmate")
        #expect(spec.boot == .uefi(UEFIBoot(variableStore: bundle.url.appending(path: "nvram.bin"))))
        #expect(spec.machineIdentifierFile == bundle.url.appending(path: "machine-identifier.bin"))
        #expect(
            spec.disks == [
                DiskSpec(image: bundle.url.appending(path: "disk.img")),
                DiskSpec(image: bundle.url.appending(path: "cidata.iso"), readOnly: true),
            ])
        #expect(spec.serialConsoleLog == bundle.url.appending(path: "serial.log"))
        #expect(spec.network == .nat(macAddress: mac))
        #expect(spec.guestSystem == .linux)
        try spec.validate()
    }

    // A client names the handed ISO, and its copy stays in the bundle's copied-disc folder whatever the name.
    @Test func keepsACopiedDiscInItsFolder() {
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: configuration().id)
        #expect(bundle.copiedDisc(named: "debian.iso") == bundle.copiedDiscs.appending(path: "debian.iso"))
        #expect(bundle.copiedDisc(named: "../../config.json") == bundle.copiedDiscs.appending(path: "config.json"))
        for name in ["..", ".", "", "/"] {
            #expect(bundle.copiedDisc(named: name) == bundle.copiedDiscs.appending(path: "disc.iso"), "\(name)")
        }
        #expect(bundle.holdsCopiedDisc(bundle.copiedDisc(named: "..")))
    }

    @Test(arguments: ["dev", "a", "web-01", String(repeating: "x", count: 63)])
    func acceptsHostNames(_ name: String) throws {
        var machine = configuration(name: "Dev Box")
        machine.hostName = name
        try machine.validate()
    }

    @Test(arguments: ["", "Dev", "-dev", "dev-", "dev_1", "dev.local", "dev box", String(repeating: "x", count: 64)])
    func rejectsHostNamesThatAreNotDNSLabels(_ name: String) {
        var machine = configuration(name: "Dev Box")
        machine.hostName = name
        #expect(throws: MachineConfigurationError.invalidHostName(name)) { try machine.validate() }
    }

    @Test func rejectsNamesThatAreNoNames() {
        #expect(throws: MachineConfigurationError.invalidName("a/b", .separator)) {
            try configuration(name: "a/b").validate()
        }
    }

    // ADR-0094: a start on another version, not a rebuild of one, saves the machine first.
    @Test func namesTheBuildBeforeAStartOnAnotherVersion() throws {
        let earlier = AppBuild(version: "0.2.0", signature: "aaaa1111")
        let later = AppBuild(version: "0.3.0", signature: "bbbb2222")
        func lastRan(_ build: AppBuild?, isEphemeral: Bool = false) -> MachineConfiguration {
            var machine = configuration()
            machine.lastBuild = build
            machine.isEphemeral = isEphemeral
            return machine
        }

        #expect(lastRan(earlier).buildBefore(later)?.isIdentical(to: earlier) == true)
        #expect(lastRan(later).buildBefore(earlier)?.isIdentical(to: later) == true, "a downgrade")
        #expect(lastRan(AppBuild(version: "0.3.0", signature: "cccc3333")).buildBefore(later) == nil, "a rebuild")
        #expect(lastRan(nil).buildBefore(later) == nil)
        #expect(lastRan(earlier).buildBefore(nil) == nil)
        #expect(lastRan(earlier, isEphemeral: true).buildBefore(later) == nil)
        var quiet = lastRan(earlier)
        quiet.snapshotPolicy = .none
        #expect(quiet.buildBefore(later)?.isIdentical(to: earlier) == true, "whatever the policy's switches say")
        let unsigned = AppBuild.unsigned(version: "0.1.0")
        #expect(lastRan(unsigned).buildBefore(earlier)?.isIdentical(to: unsigned) == true)
        #expect(lastRan(unsigned).buildBefore(.unsigned(version: "0.2.0"))?.isIdentical(to: unsigned) == true)

        let recorded = try MachineConfiguration.decode(lastRan(later).encoded())
        #expect(recorded.lastBuild?.isIdentical(to: later) == true)
        let bytes = try configuration().encoded()
        #expect(!String(decoding: bytes, as: UTF8.self).contains("lastBuild"))
        let decoded = try MachineConfiguration.decode(bytes)
        #expect(decoded.lastBuild == nil && decoded.version == 2)
    }

    @Test func rejectsDisksTooSmallOrNotInBlocks() {
        #expect(throws: MachineConfigurationError.invalidDiskSize(1 << 30)) {
            try configuration(diskSize: 1 << 30).validate()
        }
        #expect(throws: MachineConfigurationError.invalidDiskSize((8 << 30) + 1)) {
            try configuration(diskSize: (8 << 30) + 1).validate()
        }
    }
}

// An engine machine's processor is written when it is made and never at a start (ADR-0096).
extension MachineConfigurationTests {
    func firmwareBoot(of machine: MachineConfiguration) -> FirmwareBoot? {
        let spec = machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
        guard case .firmware(let boot) = spec.boot else { return nil }
        return boot
    }

    // config.json as an earlier build wrote it, with the processor it was made with or none.
    func windowsJSON(processor: [String: Any]?) throws -> Data {
        var object = try #require(
            JSONSerialization.jsonObject(with: try configuration(system: .windows).encoded()) as? [String: Any])
        object["processor"] = processor
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func newEngineMachinesGetTheStandardProcessor() {
        #expect(configuration(system: .windows).processor == .standard)
        #expect(configuration(system: .linux).processor == nil)
        #expect(configuration(system: .macOS).processor == nil)
    }

    // A build with another standard leaves a machine made before it as it was.
    @Test func keepsTheProcessorItWasMadeWith() throws {
        let data = try windowsJSON(processor: [
            "manufacturer": "OSMates", "name": "Older Default CPU", "clockSpeed": 2000, "midr": 0x610F_0001,
        ])

        let machine = try MachineConfiguration.decode(data)

        let older = ProcessorModel(
            manufacturer: "OSMates", name: "Older Default CPU", clockSpeed: 2000, midr: 0x610F_0001)
        #expect(machine.processor == older)
        try machine.validate()
        #expect(firmwareBoot(of: machine)?.processor == older)
        #expect(try MachineConfiguration.decode(try machine.encoded()).processor == older)
    }

    // No compatibility path: such a machine lists, and then refuses to start or clone (ADR-0096 point 9).
    @Test func aWindowsMachineWithoutAProcessorDoesNotValidate() throws {
        let machine = try MachineConfiguration.decode(try windowsJSON(processor: nil))

        #expect(machine.processor == nil)
        #expect(throws: VirtualMachineSpecError.noProcessor) { try machine.validate() }
    }

    @Test func aVirtualizationMachineCannotCarryAProcessor() {
        var machine = configuration()
        machine.processor = .standard

        #expect(throws: ProcessorModelError.notOnThisEngine) { try machine.validate() }
        let made = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 16 << 30, network: nil,
            account: GuestAccount(user: "me"), processor: .standard)
        #expect(throws: ProcessorModelError.notOnThisEngine) { try made.validate() }
    }

    @Test func hardwareCarriesTheProcessor() {
        var machine = configuration(system: .windows)
        #expect(machine.hardware.processor == .standard)

        var hardware = machine.hardware
        hardware.processor?.name = "Renamed CPU"
        machine.hardware = hardware

        #expect(machine.processor?.name == "Renamed CPU")
        #expect(machine.processor?.midr == ProcessorModel.standard.midr)
    }

    @Test func anAbsentKeepsMacAwakeIsOff() throws {
        var machine = configuration()
        let object = try #require(JSONSerialization.jsonObject(with: try machine.encoded()) as? [String: Any])
        #expect(object["keepsMacAwake"] == nil, "nothing writes it until it is set")
        #expect(machine.spec(in: MachineBundle(library: URL(filePath: "/M"), id: machine.id)).keepsMacAwake == nil)

        machine.keepsMacAwake = true
        #expect(try MachineConfiguration.decode(try machine.encoded()).keepsMacAwake == true)
    }

    // ADR-0123 point 1: off by default, and nothing writes it until it is set.
    @Test func anAbsentStartsAtLoginIsOff() throws {
        var machine = configuration()
        #expect(machine.startsAtLogin == nil)
        let object = try #require(JSONSerialization.jsonObject(with: try machine.encoded()) as? [String: Any])
        #expect(object["startsAtLogin"] == nil)
        var decoded = object
        decoded["startsAtLogin"] = nil
        let data = try JSONSerialization.data(withJSONObject: decoded)
        #expect(try MachineConfiguration.decode(data).startsAtLogin == nil)

        machine.startsAtLogin = true
        #expect(try MachineConfiguration.decode(try machine.encoded()).startsAtLogin == true)
    }

    // ADR-0158: off by default, and nothing writes it until it is set.
    @Test func anAbsentWatchdogIsOff() throws {
        var machine = configuration()
        #expect(machine.watchdog == nil)
        let object = try #require(JSONSerialization.jsonObject(with: try machine.encoded()) as? [String: Any])
        #expect(object["watchdog"] == nil)

        machine.watchdog = true
        #expect(try MachineConfiguration.decode(try machine.encoded()).watchdog == true)
    }

    // ADR-0114: nil is unknown, and nothing writes either key until it is set.
    @Test func recordsTheWindowsDriverSetOnlyOnceSet() throws {
        var machine = configuration(system: .windows)
        let object = try #require(JSONSerialization.jsonObject(with: try machine.encoded()) as? [String: Any])
        #expect(object["windowsDrivers"] == nil && object["windowsDriversUndone"] == nil)

        machine.windowsDrivers = WindowsDriverRecord(
            set: WindowsDriverSet.current.id, name: WindowsDriverSet.current.name,
            date: Date(timeIntervalSince1970: 1_793_000_000.7), snapshot: UUID(), snapshotName: "Before",
            results: [
                WindowsDriverResult(item: .viogpudo, pnputil: 259, hasDevice: true),
                WindowsDriverResult(msiexec: 1603),
            ])
        machine.windowsDriversUndone = "0123456789abcdef"
        let decoded = try MachineConfiguration.decode(try machine.encoded())
        #expect(decoded.windowsDrivers == machine.windowsDrivers && decoded.windowsDriversUndone == "0123456789abcdef")
        #expect(decoded.windowsDrivers?.date == Date(timeIntervalSince1970: 1_793_000_000))
    }

    // ADR-0134 decision 1: off for every new machine, and nothing writes it until it is set; the spec carries it.
    @Test func rosettaIsOffWhenAbsent() throws {
        var machine = configuration()
        #expect(machine.rosetta == nil)
        let object = try #require(JSONSerialization.jsonObject(with: try machine.encoded()) as? [String: Any])
        #expect(object["rosetta"] == nil)
        let bundle = MachineBundle(library: URL(filePath: "/M"), id: machine.id)
        #expect(machine.spec(in: bundle).rosetta == nil)

        machine.rosetta = true
        #expect(try MachineConfiguration.decode(try machine.encoded()).rosetta == true)
        #expect(machine.spec(in: bundle).rosetta == true)
    }

    @Test func onlyALinuxMachineTakesRosetta() throws {
        var linux = configuration()
        linux.rosetta = true
        try linux.validate()
        #expect(linux.takesRosetta)

        for system in [GuestOperatingSystem.macOS, .windows] {
            var machine = configuration(system: system)
            machine.display = DisplaySpec(width: 1920, height: 1080)
            #expect(!machine.takesRosetta)
            machine.rosetta = true
            #expect(throws: VirtualMachineSpecError.invalidRosetta(.notOnThisMachine)) { try machine.validate() }
        }
    }

    // Absent is off; only a Linux machine with a display takes it, and the spec carries it (ADR-0157).
    @Test func aLinuxOrWindowsMachineWithADisplayTakesAcceleration() throws {
        var linux = configuration()
        let bundle = MachineBundle(library: URL(filePath: "/M"), id: linux.id)
        let object = try #require(JSONSerialization.jsonObject(with: try linux.encoded()) as? [String: Any])
        #expect(object["acceleratedGraphics"] == nil)
        #expect(!linux.takesAcceleratedGraphics)
        linux.acceleratedGraphics = true
        #expect(throws: VirtualMachineSpecError.invalidAcceleratedGraphics(.notOnThisMachine)) { try linux.validate() }

        linux.display = DisplaySpec(width: 1280, height: 800)
        try linux.validate()
        #expect(linux.takesAcceleratedGraphics && linux.spec(in: bundle).hasAcceleratedGraphics)
        #expect(try MachineConfiguration.decode(try linux.encoded()).acceleratedGraphics == true)

        var macOS = configuration(system: .macOS)
        macOS.display = DisplaySpec(width: 1920, height: 1080)
        #expect(!macOS.takesAcceleratedGraphics)
        macOS.acceleratedGraphics = true
        #expect(throws: VirtualMachineSpecError.invalidAcceleratedGraphics(.notOnThisMachine)) { try macOS.validate() }

        // Windows on the engine has it without the setting (ADR-0193).
        var windows = configuration(system: .windows)
        windows.display = DisplaySpec(width: 1920, height: 1080)
        #expect(windows.takesAcceleratedGraphics && windows.acceleratedGraphics == nil)
        try windows.validate()
        #expect(windows.spec(in: bundle).hasAcceleratedGraphics)
    }

    // config.json without sound is quiet on a macOS machine as on the engine, and Linux has none (ADR-0144).
    @Test func aMacOSMachineWithoutSoundIsQuiet() throws {
        var machine = configuration(system: .macOS)
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: machine.id)
        machine.display = DisplaySpec(width: 1920, height: 1080)
        #expect(machine.takesSound && machine.sound == nil)
        #expect(machine.spec(in: bundle).sound == .quiet)
        #expect(machine.spec(in: bundle).frameworkSound == nil, "osmatesd chooses it at the launch")
        machine.sound = .standard
        #expect(machine.spec(in: bundle).sound == .standard)
        try machine.validate()
    }

    @Test func aLinuxMachineOnVirtualizationHasNone() {
        let linux = configuration()
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: linux.id)
        #expect(!linux.takesSound)
        #expect(linux.spec(in: bundle).sound == nil)
    }

    // A Linux desktop's creation gives it settings, which carry the device into every spec (ADR-0144 point 10).
    @Test func aLinuxDesktopWithSettingsHasSound() throws {
        var desktop = configuration()
        desktop.sound = .standard
        let bundle = MachineBundle(library: URL(filePath: "/Library/Machines"), id: desktop.id)
        #expect(desktop.takesSound)
        #expect(desktop.spec(in: bundle).sound == .standard && desktop.spec(in: bundle).takesSound)
        #expect(desktop.spec(in: bundle).frameworkSound == nil, "osmatesd chooses it at the launch")
        try desktop.validate()
    }
}
