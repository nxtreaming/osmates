import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct MachineSettingChangeTests {
    static func machine(_ system: GuestOperatingSystem) -> MachineConfiguration {
        MachineConfiguration(
            name: "vm", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "me"))
    }

    static func spec(of machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    @Test func appliesClipboardToConfigurationAndSpec() throws {
        var machine = Self.machine(.windows)
        var spec = Self.spec(of: machine)
        let change = MachineSettingChange.clipboard(.toMac)

        try change.validate(for: spec)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(machine.clipboard == .toMac && spec.clipboard == .toMac)
        #expect(change.description == "clipboard to-mac")
    }

    @Test func linuxSharesItsClipboard() throws {
        var machine = Self.machine(.linux)
        var spec = Self.spec(of: machine)
        let change = MachineSettingChange.clipboard(.both)

        try change.validate(for: spec)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(machine.clipboard == .both && spec.clipboard == .both)
        try machine.validate()
    }

    @Test func macOSSharesItsClipboard() throws {
        let spec = Self.spec(of: Self.machine(.macOS))
        try MachineSettingChange.clipboard(.both).validate(for: spec)
        try MachineSettingChange.clipboard(.off).validate(for: spec)
        var unknown = spec
        unknown.guestSystem = nil
        #expect(throws: ClipboardError.notOnThisGuest(nil)) {
            try MachineSettingChange.clipboard(.toGuest).validate(for: unknown)
        }
    }

    // `vm set --cpus` gives a macOS machine the fewer CPUs asked, down to its restore image's 2, and raises none.
    @Test func macOSTakesTheCPUsAsked() throws {
        var machine = Self.machine(.macOS)
        machine.requirements = MachineRequirements(cpuCount: 2, memorySize: 4 << 30)
        let spec = Self.spec(of: machine)
        let limits = ResourceLimits(of: machine, host: .fake)
        let change = MachineSettingChange.cpuCount(2)

        try change.validate(for: spec, limits: limits)
        change.apply(to: &machine)

        #expect(change.timing == .whileStopped)
        #expect(machine.cpuCount == 2 && Self.spec(of: machine).cpuCount == 2, "the next start's")
        #expect(throws: ResourceLimitsError.cpuCount(1, allowed: 2...10)) {
            try MachineSettingChange.cpuCount(1).validate(for: spec, limits: limits)
        }
    }

    @Test func hostOnlyChangesWhileStopped() throws {
        var machine = Self.machine(.linux)
        machine.network = .nat(macAddress: .randomLocallyAdministered())
        let address = machine.network?.macAddress
        let change = MachineSettingChange.network(.hostOnly(name: "lab"))

        try change.validate(for: Self.spec(of: machine))
        change.apply(to: &machine)

        #expect(change.timing == .whileStopped)
        #expect(machine.network?.macAddress == address)
        #expect(machine.daemonNetwork == NetworkSpec(name: "lab", mode: .hostOnly))
        #expect(change.description == "network host-only:lab")
    }

    @Test func addsReplacesAndRemovesShares() throws {
        var machine = Self.machine(.windows)
        let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))
        let add = MachineSettingChange.share(work)
        try add.validate(for: Self.spec(of: machine))
        add.apply(to: &machine)
        #expect(machine.shares == [work])
        #expect(add.description == "share work at /Users/me/work")

        // The same name, ignoring case, replaces the share in its place.
        let readOnly = SharedFolder(name: "Work", folder: URL(filePath: "/Users/me/work"), readOnly: true)
        MachineSettingChange.share(SharedFolder(name: "docs", folder: URL(filePath: "/Users/me/docs")))
            .apply(to: &machine)
        let replace = MachineSettingChange.share(readOnly)
        try replace.validate(for: Self.spec(of: machine))
        replace.apply(to: &machine)
        #expect(machine.shares.map(\.name) == ["Work", "docs"] && machine.shares[0].readOnly)
        #expect(replace.description == "share Work at /Users/me/work, read-only")

        var spec = Self.spec(of: machine)
        let remove = MachineSettingChange.unshare(name: "WORK")
        try remove.validate(for: spec)
        remove.apply(to: &machine)
        remove.apply(to: &spec)
        #expect(machine.shares.map(\.name) == ["docs"] && spec.shares?.map(\.name) == ["docs"])
        #expect(throws: SharedFolderError.noSuchShare("work")) {
            try MachineSettingChange.unshare(name: "work").validate(for: spec)
        }
    }

    @Test func refusesASharedFolderThatOverlapsAnother() throws {
        var machine = Self.machine(.windows)
        machine.shares = [SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))]
        let inside = MachineSettingChange.share(
            SharedFolder(name: "inner", folder: URL(filePath: "/Users/me/Work/inner")))
        #expect(throws: SharedFolderError.overlapping("work", "inner")) {
            try inside.validate(for: Self.spec(of: machine))
        }
    }

    @Test(arguments: [GuestOperatingSystem.windows, .linux])
    func shortcutsApplyToConfigurationAndSpec(system: GuestOperatingSystem) throws {
        var machine = Self.machine(system)
        var spec = Self.spec(of: machine)
        #expect(machine.shortcuts == nil && spec.shortcuts == nil, "nothing writes it at create")
        let change = MachineSettingChange.shortcuts(.pc)

        try change.validate(for: spec)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(machine.shortcuts == .pc && spec.shortcuts == .pc)
        #expect(Self.spec(of: machine).shortcuts == .pc, "the spec takes it from the configuration")
        #expect(change.description == "shortcuts pc")
        #expect(change.applied(to: machine.shares) == machine.shares)
        try machine.validate()
    }

    @Test func shortcutsAreRefusedForMacOS() throws {
        var machine = Self.machine(.macOS)
        #expect(throws: ShortcutProfileError.notOnMacOS) {
            try MachineSettingChange.shortcuts(.mac).validate(for: Self.spec(of: machine))
        }
        machine.display = DisplaySpec(width: 1920, height: 1200)
        try machine.validate()
        machine.shortcuts = .mac
        #expect(throws: VirtualMachineSpecError.invalidShortcuts(.notOnMacOS)) { try machine.validate() }
        #expect(ShortcutProfileError.notOnMacOS.description == "macOS machines get the Mac's keys as they are.")
    }

    // A spec file may leave the system out; a macOS boot still runs macOS.
    @Test func aMacOSBootWithoutASystemRefusesShortcuts() throws {
        var machine = Self.machine(.macOS)
        machine.display = DisplaySpec(width: 1920, height: 1200)
        var spec = Self.spec(of: machine)
        spec.guestSystem = nil
        #expect(spec.system == .macOS)
        #expect(ShortcutProfile.effective(spec.shortcuts, for: spec.system) == nil)
        #expect(throws: ShortcutProfileError.notOnMacOS) { try MachineSettingChange.shortcuts(.pc).validate(for: spec) }
        try spec.validate()
        spec.shortcuts = .pc
        #expect(throws: VirtualMachineSpecError.invalidShortcuts(.notOnMacOS)) { try spec.validate() }
    }

    // Virtualization.framework's machines take shares as the engine's do (ADR-0082).
    @Test(arguments: [GuestOperatingSystem.linux, .macOS])
    func takesSharesOnVirtualizationMachines(system: GuestOperatingSystem) throws {
        let share = MachineSettingChange.share(SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work")))
        try share.validate(for: Self.spec(of: Self.machine(system)))
        let overlapping = MachineSettingChange.share(SharedFolder(name: "all", folder: URL(filePath: "/Users")))
        var spec = Self.spec(of: Self.machine(system))
        spec.shares = [SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))]
        #expect(throws: SharedFolderError.overlapping("work", "all")) { try overlapping.validate(for: spec) }
    }

    // Forwards change while the machine runs, and a replaced one keeps its place (ADR-0084).
    @Test func addsReplacesAndRemovesForwards() throws {
        var machine = Self.machine(.linux)
        var spec = Self.spec(of: machine)
        let web = PortForward(hostPort: 8080, guestPort: 80)
        let dns = PortForward(transport: .udp, hostPort: 15353, guestPort: 53)
        for change in [MachineSettingChange.forward(web), .forward(dns)] {
            try change.validate(for: spec)
            change.apply(to: &machine)
            change.apply(to: &spec)
        }
        let moved = PortForward(hostPort: 8080, guestPort: 81)
        MachineSettingChange.forward(moved).apply(to: &machine)
        #expect(machine.forwards == [moved, dns])
        #expect(spec.forwards == [web, dns])

        let remove = MachineSettingChange.unforward(web.key)
        try remove.validate(for: spec)
        remove.apply(to: &spec)
        #expect(spec.forwards == [dns])
        #expect(throws: PortForwardError.noSuchForward(web.key, machine: "vm")) { try remove.validate(for: spec) }
        MachineSettingChange.unforward(dns.key).apply(to: &spec)
        #expect(spec.forwards == nil)
        #expect(
            PortForwardError.noSuchForward(web.key, machine: "vm").description
                == "vm has no forward of Mac port 8080 (tcp).")
    }

    @Test func forwardsChangeLiveAndSayWhatTheyDo() throws {
        let web = PortForward(hostPort: 8080, guestPort: 80)
        #expect(MachineSettingChange.forward(web).timing == .live)
        #expect(MachineSettingChange.unforward(web.key).timing == .live)
        #expect(MachineSettingChange.forward(web).description == "forward tcp 8080 to localhost:80")
        #expect(MachineSettingChange.unforward(web.key).description == "unforward tcp 8080")
        var spec = Self.spec(of: Self.machine(.windows))
        spec.forwards = (0..<32).map { PortForward(hostPort: 20_000 + UInt16($0), guestPort: 80) }
        #expect(throws: PortForwardError.tooMany) { try MachineSettingChange.forward(web).validate(for: spec) }
        try MachineSettingChange.forward(PortForward(hostPort: 20_000, guestPort: 81)).validate(for: spec)
    }

    // ADR-0096: an engine machine's processor is renamed while the machine is stopped; its maker, speed and MIDR_EL1
    // stay.
    @Test func processorNameWaitsForAStop() {
        #expect(MachineSettingChange.processorName("Lab CPU").timing == .whileStopped)
    }

    @Test(arguments: [GuestOperatingSystem.linux, .macOS])
    func refusesARenameOffTheEngine(system: GuestOperatingSystem) {
        #expect(throws: ProcessorModelError.notOnThisEngine) {
            try MachineSettingChange.processorName("Lab CPU").validate(for: Self.spec(of: Self.machine(system)))
        }
    }

    @Test func refusesARenameWithoutAProcessor() {
        var machine = Self.machine(.windows)
        machine.processor = nil
        #expect(throws: VirtualMachineSpecError.noProcessor) {
            try MachineSettingChange.processorName("Lab CPU").validate(for: Self.spec(of: machine))
        }
    }

    @Test(arguments: ["", "x\u{0}"])
    func refusesInvalidNames(name: String) {
        #expect(throws: ProcessorModelError.invalidName(name)) {
            try MachineSettingChange.processorName(name).validate(for: Self.spec(of: Self.machine(.windows)))
        }
    }

    @Test func renamingKeepsTheRest() throws {
        var machine = Self.machine(.windows)
        var spec = Self.spec(of: machine)
        let before = spec
        let change = MachineSettingChange.processorName("Lab CPU")

        try change.validate(for: spec)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(
            machine.processor
                == ProcessorModel(manufacturer: "OSMates", name: "Lab CPU", clockSpeed: 3072, midr: 0x610F_0000))
        #expect(spec == before, "a running worker never takes it")
        try machine.validate()
    }

    @Test func describesTheChange() {
        #expect(MachineSettingChange.processorName("Lab CPU").description == "processor name Lab CPU")
    }

    // Only recorded, at any time; off is the setting's absence (ADR-0101 point 2).
    @Test func recordingAppliesAtAnyTime() throws {
        var machine = Self.machine(.linux)
        var spec = Self.spec(of: machine)
        let before = spec
        let on = MachineSettingChange.recording(.on)
        #expect(on.timing == .anyTime)
        try on.validate(for: spec)
        on.apply(to: &machine)
        on.apply(to: &spec)
        #expect(machine.recording == .on && spec == before, "no worker takes it")
        MachineSettingChange.recording(.off).apply(to: &machine)
        #expect(machine.recording == nil)
        #expect(on.description == "recording on")
        let video = MachineSettingChange.recording(.video)
        #expect(video.timing == .anyTime)
        video.apply(to: &machine)
        #expect(machine.recording == .video && video.description == "recording video")
    }

    // Each setting on and off: when it applies, whether the running machine takes it, and off as its absence.
    struct OnOff: Sendable, CustomTestStringConvertible {
        var words: String
        var machine: MachineConfiguration
        var timing: MachineSettingChange.Timing
        var limits: ResourceLimits?
        var change: @Sendable (Bool) -> MachineSettingChange
        var value: @Sendable (MachineConfiguration) -> Bool?
        // What a spec that has it holds; nil for a setting that only osmatesd reads.
        var inSpec: (@Sendable (VirtualMachineSpec) -> Bool)?

        var testDescription: String { "\(words), \(machine.operatingSystem)" }
    }

    static let onOff: [OnOff] = {
        let systems: [GuestOperatingSystem] = [.windows, .linux, .macOS]
        var display = machine(.linux)
        display.display = DisplaySpec(width: 1280, height: 800)
        let nested = ResourceLimits(
            cpuCounts: 1...10, memorySizes: (1 << 30)...(16 << 30), hostProcessors: 12, hostMemory: 24 << 30,
            nestedVirtualization: true)
        // Any time, on either engine, and live: the running machine's worker takes it (ADR-0109).
        return systems.map { system in
            OnOff(
                words: "keep the Mac awake", machine: machine(system), timing: .live,
                change: { .keepsMacAwake($0) }, value: \.keepsMacAwake, inSpec: { $0.keepsMacAwake == true })
        }
            // Only recorded, at any time: a running machine goes on as it is, and no worker takes it (ADR-0123 point 1).
            + systems.map { system in
                OnOff(
                    words: "start at login", machine: machine(system), timing: .anyTime,
                    change: { .startsAtLogin($0) }, value: \.startsAtLogin)
            }
            // Only recorded, at any time: osmatesd reads it, and no worker takes it (ADR-0158).
            + systems.map { system in
                OnOff(
                    words: "watchdog", machine: machine(system), timing: .anyTime, change: { .watchdog($0) },
                    value: \.watchdog)
            } + [
                // It adds a device, so only a stopped machine takes it (ADR-0134 decision 1).
                OnOff(
                    words: "Rosetta", machine: machine(.linux), timing: .whileStopped, change: { .rosetta($0) },
                    value: \.rosetta, inSpec: { $0.rosetta == true }),
                // A Linux machine with a display, from its next start (ADR-0157).
                OnOff(
                    words: "3D acceleration", machine: display, timing: .whileStopped,
                    change: { .acceleratedGraphics($0) }, value: \.acceleratedGraphics,
                    inSpec: { $0.hasAcceleratedGraphics }),
                // ADR-0205: off by default, offered where this Mac's engine gives it.
                OnOff(
                    words: "nested virtualization", machine: machine(.windows), timing: .whileStopped, limits: nested,
                    change: { .nestedVirtualization($0) }, value: \.nestedVirtualization,
                    inSpec: { $0.nestedVirtualization == true }),
                // A machine on the engine has a security key only once the person turns it on (ADR-0199).
                OnOff(
                    words: "security key", machine: machine(.windows), timing: .whileStopped,
                    change: { .securityKey($0) }, value: \.securityKey, inSpec: { $0.securityKey != nil }),
            ]
    }()

    @Test(arguments: onOff) func turnsOnAndOff(_ setting: OnOff) throws {
        var machine = setting.machine
        var spec = Self.spec(of: machine)
        let before = spec
        let on = setting.change(true)
        #expect(setting.inSpec?(spec) != true, "off until the person turns it on")

        try on.validate(for: spec, limits: setting.limits)
        on.apply(to: &machine)
        on.apply(to: &spec)

        #expect(on.timing == setting.timing)
        #expect(setting.value(machine) == true)
        if setting.timing == .live {
            #expect(setting.inSpec?(spec) == true, "the running machine's worker takes it")
        } else {
            #expect(spec == before, "a running machine's spec never takes it")
        }
        if let inSpec = setting.inSpec {
            #expect(inSpec(Self.spec(of: machine)), "the next start has it")
        }
        #expect(on.description == "\(setting.words) on")
        let off = setting.change(false)
        off.apply(to: &machine)
        #expect(setting.value(machine) == nil, "off is absent")
        #expect(off.description == "\(setting.words) off")
    }

    @Test func theWatchdogIsAuditedByItsKey() {
        #expect(AuditDetail.settingChange(.watchdog(true)) == ["watchdog": true])
    }

    // Only a Linux guest of Virtualization.framework (ADR-0134 decision 1).
    @Test func rosettaIsRefusedOnOtherMachines() {
        for change in [MachineSettingChange.rosetta(true), .rosetta(false)] {
            for system in [GuestOperatingSystem.macOS, .windows] {
                var other = Self.machine(system)
                other.display = DisplaySpec(width: 1920, height: 1080)
                #expect(throws: RosettaError.notOnThisMachine) { try change.validate(for: Self.spec(of: other)) }
            }
        }
        var firmware = Self.spec(of: Self.machine(.windows))
        firmware.guestSystem = .linux
        #expect(throws: RosettaError.notOnThisMachine) {
            try MachineSettingChange.rosetta(true).validate(for: firmware)
        }
    }

    @Test func accelerationNeedsADisplayAndAnotherSystemThanMacOS() throws {
        let on = MachineSettingChange.acceleratedGraphics(true)
        #expect(throws: AcceleratedGraphicsError.notOnThisMachine) {
            try on.validate(for: Self.spec(of: Self.machine(.linux)))
        }
        var macOS = Self.machine(.macOS)
        macOS.display = DisplaySpec(width: 1920, height: 1080)
        #expect(throws: AcceleratedGraphicsError.notOnThisMachine) { try on.validate(for: Self.spec(of: macOS)) }
        // Windows on the engine has it by default, and turning it off writes false (ADR-0193).
        var windows = Self.machine(.windows)
        windows.display = DisplaySpec(width: 1920, height: 1080)
        try on.validate(for: Self.spec(of: windows))
        MachineSettingChange.acceleratedGraphics(false).apply(to: &windows)
        #expect(windows.acceleratedGraphics == false)
        // On the engine too (ADR-0193).
        var engine = Self.machine(.linux)
        engine.chosenEngine = .hypervisor
        engine.display = DisplaySpec(width: 1280, height: 800)
        try on.validate(for: Self.spec(of: engine))
        on.apply(to: &engine)
        #expect(Self.spec(of: engine).hasAcceleratedGraphics && Self.spec(of: engine).boot.engine == .hypervisor)
    }

    // From the next start (ADR-0144).
    @Test func muteAndMicrophoneValidateForMacOSOnVirtualization() throws {
        var machine = Self.machine(.macOS)
        machine.display = DisplaySpec(width: 1920, height: 1200)
        let spec = Self.spec(of: machine)
        for change in [MachineSettingChange.mute(false), .microphone(true)] {
            try change.validate(for: spec)
            change.apply(to: &machine)
        }
        #expect(machine.sound == SoundSettings(muted: false, microphone: true))
    }

    @Test func theyAreRefusedForLinuxOnVirtualization() {
        let spec = Self.spec(of: Self.machine(.linux))
        #expect(throws: SoundError.notOnThisMachine) { try MachineSettingChange.mute(false).validate(for: spec) }
        #expect(throws: SoundError.notOnThisMachine) { try MachineSettingChange.microphone(true).validate(for: spec) }
    }

    // A Linux desktop has settings from its creation, so both change as on macOS (ADR-0144 point 10).
    @Test func aLinuxDesktopTakesThem() throws {
        var machine = Self.machine(.linux)
        machine.sound = .standard
        let spec = Self.spec(of: machine)
        for change in [MachineSettingChange.mute(true), .microphone(true)] {
            try change.validate(for: spec)
            change.apply(to: &machine)
        }
        #expect(machine.sound == SoundSettings(muted: true, microphone: true))
    }

    // ADR-0152: a disc changes while the machine runs, in a drive the machine has and the person may change.
    @Test func aDiscIsLiveAndChangesDriveOne() throws {
        var machine = Self.machine(.windows)
        var spec = Self.spec(of: machine)
        let disc = URL(filePath: "/Users/me/osmdisc1.iso")
        let insert = MachineSettingChange.disc(.insert(disc, drive: 1, force: false))
        #expect(insert.timing == .live)
        try insert.validate(for: spec)
        insert.apply(to: &machine)
        insert.apply(to: &spec)
        #expect(machine.disc == disc && spec.discDrives == [DiscDrive(disc: disc)])
        #expect(insert.description == "disc osmdisc1.iso in drive 1")

        let eject = MachineSettingChange.disc(.eject(drive: 1, force: true))
        eject.apply(to: &machine)
        eject.apply(to: &spec)
        #expect(machine.disc == nil && spec.discDrives == [DiscDrive()])
        #expect(eject.description == "eject drive 1, forced")
    }

    @Test func aDiscChangeNeedsADriveThePersonMayChange() throws {
        var spec = Self.spec(of: Self.machine(.windows))
        #expect(throws: DiscDriveError.noSuchDrive(2)) {
            try MachineSettingChange.disc(.eject(drive: 2, force: false)).validate(for: spec)
        }
        #expect(throws: DiscDriveError.noSuchDrive(0)) {
            try MachineSettingChange.disc(.eject(drive: 0, force: false)).validate(for: spec)
        }
        for far in [Int.min, .max] {
            #expect(throws: DiscDriveError.noSuchDrive(far)) {
                try MachineSettingChange.disc(.eject(drive: far, force: false)).validate(for: spec)
            }
            var applied = spec
            MachineSettingChange.disc(.eject(drive: far, force: false)).apply(to: &applied)
            #expect(applied == spec)
        }
        spec.discDrives?.append(DiscDrive(disc: URL(filePath: "/Machines/x.osmate/agent.iso"), isRequired: true))
        #expect(throws: DiscDriveError.required(2)) {
            try MachineSettingChange.disc(.eject(drive: 2, force: false)).validate(for: spec)
        }
        #expect(throws: DiscDriveError.self) {
            try MachineSettingChange.disc(.insert(URL(string: "https://example.com/x.iso")!, drive: 1, force: false))
                .validate(for: spec)
        }
    }
}
