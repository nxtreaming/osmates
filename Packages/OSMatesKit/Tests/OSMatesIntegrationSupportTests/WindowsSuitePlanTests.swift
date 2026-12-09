import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

struct WindowsSuitePlanTests {
    typealias Plan = WindowsSuitePlan
    typealias Manifest = WindowsBaseManifest

    static let ids = ["install", "agent", "display", "pause", "shares", "click", "clipboard", "bitlocker", "moved"]

    static let steps = [
        Plan.Step("install", kind: .install),
        Plan.Step("store"),
        Plan.Step("first-desktop", needs: [.firstStart]),
        Plan.Step("agent", needs: [.agent]),
        Plan.Step("disk", needs: [.agent], setting: "OSMATES_FIO_MSI"),
        Plan.Step("clipboard", needs: [.desktop]),
    ]

    static let inputs = Manifest.Inputs(
        iso: Manifest.Media(name: "Win11_26300_Arm64.iso", sha256: "1a2b3c4d" + String(repeating: "0", count: 56)),
        firmware: Manifest.Firmware(version: "2025.02-8", sha256: "9f01aa20" + String(repeating: "1", count: 56)),
        variableStore: "5e6f" + String(repeating: "2", count: 60),
        answerDisc: "7a8b" + String(repeating: "3", count: 60),
        machine: Manifest.Machine.windows)

    static let madeAt = Date(timeIntervalSince1970: 1_791_969_120)

    static let files = [
        "disk.img": Manifest.FileStamp(size: 64 << 30, modified: madeAt),
        "nvram.bin": Manifest.FileStamp(size: 64 << 20, modified: madeAt),
    ]

    static func manifest(inputs: Manifest.Inputs = inputs) -> Manifest {
        Manifest(
            name: Manifest.name(for: inputs), madeAt: madeAt, tree: "5ffc4b9", inputs: inputs, files: files,
            devices: ["System|ACPI\\ACPI0007|", "System|ACPI\\ACPI0007|"])
    }

    // What the host sees of a base nobody touched since it was made.
    static func observed(_ manifest: Manifest) -> Manifest.Observed {
        Manifest.Observed(
            isListed: true, firmwareCode: manifest.inputs.firmware.sha256, machine: manifest.inputs.machine,
            files: manifest.files, snapshots: [])
    }

    @Test func selectsSteps() throws {
        #expect(try Plan.select("", from: Self.ids) == Self.ids)
        #expect(try Plan.select("clipboard", from: Self.ids) == ["clipboard"])
        #expect(try Plan.select("display...pause", from: Self.ids) == ["display", "pause"])
        #expect(try Plan.select("bitlocker...", from: Self.ids) == ["bitlocker", "moved"])
        #expect(try Plan.select("...agent", from: Self.ids) == ["install", "agent"])
        #expect(try Plan.select("shares,click,shares", from: Self.ids) == ["shares", "click"])
        #expect(try Plan.select("click, display", from: Self.ids) == ["display", "click"])

        let error = #expect(throws: Plan.UnknownStep.self) { try Plan.select("clipbord", from: Self.ids) }
        #expect(error?.description == "no step clipbord; the steps are: \(Self.ids.joined(separator: ", "))")
        #expect(throws: Plan.UnknownStep.self) { try Plan.select("display...nothing", from: Self.ids) }
        let reversed = #expect(throws: Plan.ReversedRange.self) { try Plan.select("pause...display", from: Self.ids) }
        #expect(reversed?.description == "pause comes after display; write display...pause")
        #expect(throws: Plan.ReversedRange.self) { try Plan.select("clipboard, moved...bitlocker", from: Self.ids) }
    }

    @Test func leavesTheInstallToTheISO() {
        let base = Self.manifest()
        let fromBase = Plan.plan(
            Self.steps, mode: .base, selection: ["install", "clipboard"], settings: [], madeTheMachine: true, base: base
        )
        #expect(
            fromBase.map(\.decision) == [
                .skipped("\(base.name) is not a fresh install; its install checks passed on 2026-10-14 at 5ffc4b9"),
                .notSelected, .notSelected, .notSelected, .notSelected, .run,
            ])

        let fromISO = Plan.plan(
            Self.steps, mode: .iso, selection: ["clipboard"], settings: [], madeTheMachine: true)
        #expect(fromISO.map(\.decision) == [.run, .notSelected, .notSelected, .notSelected, .notSelected, .run])

        let kept = Plan.plan(
            Self.steps, mode: .machine, selection: nil, settings: ["OSMATES_FIO_MSI"], madeTheMachine: false,
            base: base)
        #expect(kept.map(\.decision).dropFirst() == [.run, .notSelected, .run, .run, .run])
        #expect(
            kept.first?.decision
                == .skipped("\(base.name) is not a fresh install; its install checks passed on 2026-10-14 at 5ffc4b9"))
        let cloned = Plan.plan(
            Self.steps, mode: .machine, selection: nil, settings: ["OSMATES_FIO_MSI"], madeTheMachine: true,
            base: base)
        #expect(cloned.map(\.decision).dropFirst() == [.run, .run, .run, .run, .run])
        let named = Plan.plan(
            Self.steps, mode: .machine, selection: ["first-desktop"], settings: [], madeTheMachine: false, base: base)
        #expect(named[2].decision == .run)
    }

    // servicing-stop runs from the ISO, or when a run names it (ADR-0060).
    @Test func runsTheServicingStopFromTheISOOrWhenNamed() {
        let steps = Plan.steps
        let settings: Set<String> = ["OSMATES_WINDOWS_UPDATE"]
        func decision(_ mode: Plan.Mode, _ selection: [String]?, settings: Set<String> = settings) -> Plan.Decision? {
            Plan.plan(steps, mode: mode, selection: selection, settings: settings, madeTheMachine: true)
                .first { $0.step.id == "servicing-stop" }?.decision
        }

        #expect(decision(.iso, nil) == .run)
        #expect(decision(.base, nil) == .skipped("it runs from the ISO, or when OSMATES_WINDOWS_STEPS names it"))
        #expect(decision(.base, ["servicing-stop"]) == .run)
        #expect(decision(.machine, ["servicing-stop"]) == .run)
        #expect(decision(.iso, nil, settings: []) == .skipped("OSMATES_WINDOWS_UPDATE is not set"))
    }

    @Test func skipsForASetting() {
        let unset = Plan.plan(Self.steps, mode: .iso, selection: ["disk"], settings: [], madeTheMachine: true)
        #expect(unset[4].decision == .skipped("OSMATES_FIO_MSI is not set"))
        let set = Plan.plan(
            Self.steps, mode: .iso, selection: ["disk"], settings: ["OSMATES_FIO_MSI"], madeTheMachine: true)
        #expect(set[4].decision == .run)
    }

    @Test func listsTheSuitesSteps() throws {
        let steps = Plan.steps
        #expect(
            steps.map(\.id) == [
                "install", "secure-boot-store", "first-desktop", "agent", "agent-file", "network", "ssh", "forwards",
                "egress", "host-loopback", "smbios", "processors", "clock", "device-ids", "windows-drivers",
                "file-copy", "workspace",
                "agent-update", "agent-silence", "agent-down", "stops", "diagnostics", "restarts", "power-supply",
                "secure-boot", "display", "graphics", "display-fallback", "basic-display", "sound", "disc", "pause",
                "activity", "host-sleep", "desktop-programs", "desktop-run", "paste",
                "audit", "recording", "clipboard", "elements", "guest-data", "shares", "shares-reads", "share-events",
                "share-watch", "click", "wheel",
                "keyboard-wake", "typing", "idle-keys", "throughput", "disk", "trim", "disk-fragment", "disk-snapshot",
                "disk-clone", "disk-clone-boot", "disk-clone-delete",
                "disk-desktop-run", "disk-snapshot-delete", "disk-compact", "restart-loop", "bitlocker",
                "firmware-update", "disk-grow",
                "keyboard-layouts", "typing-layouts", "lock-and-sign-out", "power-button", "snapshot-revert",
                "memory-snapshot", "memory-snapshot-loop", "guest-requests", "suspend", "settings-and-session", "clone",
                "keyboard-bugcheck", "moved-bundle", "app-window", "install-choices", "servicing-stop",
            ])
        #expect(steps.filter { $0.kind == .install }.map(\.id) == ["install"])
        func step(_ id: String) throws -> Plan.Step { try #require(steps.first { $0.id == id }) }
        #expect(try step("install").needs.isEmpty && step("secure-boot-store").needs.isEmpty)
        #expect(try step("first-desktop").needs == [.firstStart])
        // The recording drives Notepad after the trail's step (ADR-0101).
        #expect(try step("recording").needs == [.desktop])
        #expect(try step("stops").needs == [.desktop])
        #expect(try step("diagnostics").needs == [.agent] && steps.count == 82)
        // The wheel's parts of a notch after the click (ADR-0113).
        #expect(try step("wheel").needs == [.desktop])
        #expect(steps.map(\.id).firstIndex(of: "wheel") == steps.map(\.id).firstIndex(of: "click").map { $0 + 1 })
        // The Mac's sleep after the activity meter's step (ADR-0109).
        let ids = steps.map(\.id)
        #expect(try step("host-sleep").needs == [.agent])
        #expect(ids.firstIndex(of: "host-sleep") == ids.firstIndex(of: "activity").map { $0 + 1 })
        // Windows plays and records in the signed-in session, after the display (ADR-0099).
        #expect(try step("sound").needs == [.desktop])
        #expect(try step("keyboard-wake").needs == [.desktop])
        // The agent held and stopped, after its update (ADR-0071).
        #expect(try step("agent-silence") == Plan.Step("agent-silence", needs: [.agent]))
        #expect(try step("agent-down") == Plan.Step("agent-down", needs: [.agent]))
        // Notepad's typing after the keyboard's wake (ADR-0066).
        #expect(try step("typing") == Plan.Step("typing", needs: [.desktop]))
        #expect(try step("idle-keys") == Plan.Step("idle-keys", needs: [.desktop]))
        // The agent's file as Windows sees it, right after the agent answers (ADR-0089).
        #expect(try step("agent-file") == Plan.Step("agent-file", needs: [.agent]))
        // After the agent and the network, before any step changes the machine (ADR-0056).
        #expect(try step("ssh") == Plan.Step("ssh", needs: [.agent]))
        // Forwards through the agent, after ssh (ADR-0084).
        #expect(try step("forwards") == Plan.Step("forwards", needs: [.agent]))
        #expect(steps.firstIndex { $0.id == "forwards" } == steps.firstIndex { $0.id == "ssh" }.map { $0 + 1 })
        #expect(try step("keyboard-layouts") == Plan.Step("keyboard-layouts", needs: [.desktop]))
        // The guest's layouts after the KeyRecorder's, and the install's choices only when named (ADR-0115).
        #expect(try step("typing-layouts") == Plan.Step("typing-layouts", needs: [.desktop], modes: [.base, .machine]))
        #expect(ids.firstIndex(of: "typing-layouts") == ids.firstIndex(of: "keyboard-layouts").map { $0 + 1 })
        #expect(try step("install-choices") == Plan.Step("install-choices", modes: []))
        #expect(try step("elements") == Plan.Step("elements", needs: [.desktop]))
        // The agent's copy beside two readers needs no desktop (ADR-0062).
        #expect(try step("shares-reads") == Plan.Step("shares-reads", needs: [.agent]))
        // Workspace changes must reach the guest through file events and explicit sync (ADR-0082).
        #expect(try step("share-events") == Plan.Step("share-events", needs: [.agent]))
        #expect(try step("share-watch") == Plan.Step("share-watch", needs: [.agent]))
        #expect(try step("workspace") == Plan.Step("workspace", needs: [.desktop]))
        #expect(try step("moved-bundle").needs == [.bitLocker])
        // The driver pass after the device IDs, and the display's three after `display`, the
        // graphics' probes from make integration (ADR-0114).
        #expect(try step("windows-drivers") == Plan.Step("windows-drivers", needs: [.agent]))
        #expect(ids.firstIndex(of: "windows-drivers") == ids.firstIndex(of: "device-ids").map { $0 + 1 })
        #expect(
            try step("graphics") == Plan.Step("graphics", needs: [.desktop], setting: "OSMATES_GRAPHICS_PROBES"))
        #expect(try step("display-fallback") == Plan.Step("display-fallback", needs: [.desktop]))
        #expect(try step("basic-display") == Plan.Step("basic-display", needs: [.desktop]))
        let display = try #require(ids.firstIndex(of: "display"))
        #expect(Array(ids[display...].prefix(4)) == ["display", "graphics", "display-fallback", "basic-display"])
        // The clock's step stops and starts the machine, and leaves its zone as it found it (ADR-0065).
        #expect(try step("clock") == Plan.Step("clock", needs: [.agent]))
        // After fio's measures, on a disk not yet in pieces (ADR-0075).
        #expect(try step("trim") == Plan.Step("trim", needs: [.agent]))
        #expect(
            steps.compactMap { step in step.setting.map { "\(step.id) \($0)" } } == [
                "agent-update OSMATES_AGENT_VARIANT", "graphics OSMATES_GRAPHICS_PROBES", "disk OSMATES_FIO_MSI",
                "firmware-update OSMATES_EDK2_OTHER", "servicing-stop OSMATES_WINDOWS_UPDATE",
            ])
        // The restart loop before BitLocker is on, and the stop over a staged update last, BitLocker on.
        #expect(try step("restart-loop") == Plan.Step("restart-loop", needs: [.agent]))
        #expect(steps.last?.id == "servicing-stop" && steps.last?.modes == [.iso])
        #expect(try step("restarts") == Plan.Step("restarts", needs: [.agent], modes: [.iso]))
        #expect(
            try Plan.select("bitlocker...lock-and-sign-out", from: steps.map(\.id)) == [
                "bitlocker", "firmware-update", "disk-grow", "keyboard-layouts", "typing-layouts", "lock-and-sign-out",
            ])
        // After BitLocker is on, on the run's machine (ADR-0088, ADR-0172).
        #expect(try step("disk-grow") == Plan.Step("disk-grow", needs: [.bitLocker, .desktop]))
        #expect(
            try step("firmware-update")
                == Plan.Step("firmware-update", needs: [.bitLocker, .agent], setting: "OSMATES_EDK2_OTHER"))

        // A kept clone runs every step but install, first-desktop and the ISO's own by default.
        let settings: Set<String> = [
            "OSMATES_AGENT_VARIANT", "OSMATES_GRAPHICS_PROBES", "OSMATES_FIO_MSI", "OSMATES_WINDOWS_UPDATE",
            "OSMATES_EDK2_OTHER",
        ]
        let kept = Plan.plan(
            steps, mode: .machine, selection: nil, settings: settings, madeTheMachine: false, base: Self.manifest())
        #expect(
            kept.filter { $0.decision != .run }.map(\.step.id) == [
                "install", "first-desktop", "restarts", "memory-snapshot-loop", "app-window", "install-choices",
                "servicing-stop",
            ])
    }

    // The 50-cycle memory check is opt-in and follows memory-snapshot (ADR-0064).
    @Test func runsTheMemorySnapshotLoopOnlyWhenNamed() throws {
        let steps = Plan.steps
        let ids = steps.map(\.id)
        #expect(ids.firstIndex(of: "memory-snapshot-loop") == ids.firstIndex(of: "memory-snapshot").map { $0 + 1 })
        #expect(
            try #require(steps.first { $0.id == "memory-snapshot-loop" })
                == Plan.Step("memory-snapshot-loop", needs: [.desktop], modes: []))
        func decision(_ mode: Plan.Mode, _ selection: [String]?) -> Plan.Decision? {
            Plan.plan(steps, mode: mode, selection: selection, settings: [], madeTheMachine: true)
                .first { $0.step.id == "memory-snapshot-loop" }?.decision
        }
        for mode in [Plan.Mode.iso, .base, .machine] {
            #expect(decision(mode, nil) == .skipped("it runs only when OSMATES_WINDOWS_STEPS names it"))
            #expect(decision(mode, ["memory-snapshot-loop"]) == .run)
        }
        #expect(decision(.iso, try Plan.select("snapshot-revert...suspend", from: ids)) == .run)
    }

    // The app window spike runs on the desktop, only when named (ADR-0202).
    @Test func runsTheAppWindowSpikeOnlyWhenNamed() throws {
        let steps = Plan.steps
        #expect(
            try #require(steps.first { $0.id == "app-window" }) == Plan.Step("app-window", needs: [.desktop], modes: [])
        )
        func decision(_ mode: Plan.Mode, _ selection: [String]?) -> Plan.Decision? {
            Plan.plan(steps, mode: mode, selection: selection, settings: [], madeTheMachine: true)
                .first { $0.step.id == "app-window" }?.decision
        }
        for mode in [Plan.Mode.iso, .base, .machine] {
            #expect(decision(mode, nil) == .skipped("it runs only when OSMATES_WINDOWS_STEPS names it"))
            #expect(decision(mode, ["app-window"]) == .run)
        }
    }

    // The snapshot checks run between fio's measures with the trim and BitLocker's encryption (ADR-0053).
    @Test func listsTheDiskSteps() throws {
        let ids = Plan.steps.map(\.id)
        let disk = try Plan.select("disk-fragment...disk-compact", from: ids)
        #expect(
            disk == [
                "disk-fragment", "disk-snapshot", "disk-clone", "disk-clone-boot", "disk-clone-delete",
                "disk-desktop-run", "disk-snapshot-delete", "disk-compact",
            ])
        let first = try #require(ids.firstIndex(of: "disk-fragment"))
        #expect(ids[first - 2] == "disk" && ids[first - 1] == "trim" && ids[first + disk.count] == "restart-loop")
        let steps = Plan.steps.filter { disk.contains($0.id) }
        #expect(steps.allSatisfy { $0.kind == .anyMachine && $0.setting == nil })
        #expect(steps.first?.needs == [.agent])
        #expect(steps.last?.needs == [.fragmentedDisk, .agent])
        // The disk is fragmented before the machine is started and signed in for the step.
        #expect(steps.dropFirst().dropLast().allSatisfy { $0.needs == [.fragmentedDisk, .desktop] })
        #expect(Plan.steps.filter { $0.needs.contains(.fragmentedDisk) }.count == 7)
        #expect(Plan.fragmentedExtents == 400_000)
        // A hold's copy and a delete up to its return under a second, a boot under 10; the trash's removal under 10.
        let (held, booting) = (DiskStepBounds.held, DiskStepBounds.booting)
        #expect(held == DiskStepBounds(step: 1000) && booting == DiskStepBounds(step: 10_000, target: 2000))
        #expect(held.deleting.trash == 10_000 && booting.deleting.trash == 10_000)
        #expect(
            steps.map(\.writes) == [nil, held, held, booting, held.deleting, booting.deleting, held.deleting, nil])
        #expect(Plan.steps.filter { $0.writes != nil }.map(\.id) == Array(disk.dropFirst().dropLast()))

        for mode in [Plan.Mode.iso, .base, .machine] {
            let planned = Plan.plan(
                Plan.steps, mode: mode, selection: disk, settings: [], madeTheMachine: mode != .machine,
                base: mode == .iso ? nil : Self.manifest())
            #expect(planned.filter { $0.decision == .run }.map(\.step.id) == (mode == .iso ? ["install"] : []) + disk)
        }
        let alone = Plan.plan(
            Plan.steps, mode: .machine, selection: ["disk-snapshot-delete"], settings: [], madeTheMachine: false,
            base: Self.manifest())
        #expect(alone.filter { $0.decision == .run }.map(\.step.id) == ["disk-snapshot-delete"])
    }

    @Test func namesWhatMakesABaseStale() throws {
        let base = Self.manifest()
        let now = Self.madeAt.addingTimeInterval(86_400)
        #expect(base.staleness(against: Self.inputs, observed: Self.observed(base), now: now).isEmpty)

        func reasons(_ change: (inout Manifest.Inputs) -> Void) -> [String] {
            var inputs = Self.inputs
            change(&inputs)
            return base.staleness(against: inputs, observed: Self.observed(base), now: now)
        }
        #expect(
            reasons {
                $0.iso = Manifest.Media(name: "Win11_26400.iso", sha256: "ffee0011" + $0.iso.sha256.dropFirst(8))
            }
                == [
                    "it was installed from Win11_26300_Arm64.iso (sha256 1a2b3c4d), this run's ISO is "
                        + "Win11_26400.iso (sha256 ffee0011)"
                ])
        #expect(
            reasons { $0.firmware = Manifest.Firmware(version: "2025.02-9", sha256: "3c77e0b1" + "4") } == [
                "the firmware is 2025.02-8 (sha256 9f01aa20), a new machine gets 2025.02-9 (sha256 3c77e0b1)"
            ])
        #expect(
            reasons { $0.variableStore = "abcdef12" } == [
                "the initial variable store differs (sha256 5e6f2222, this tree's sha256 abcdef12)"
            ])
        #expect(
            reasons { $0.answerDisc = "abcdef12" } == [
                "the answer disc differs (sha256 7a8b3333, this tree's sha256 abcdef12)"
            ])
        #expect(reasons { $0.machine.cpuCount = 6 } == ["it has 4 CPUs, a new machine gets 6"])
        #expect(reasons { $0.machine.memorySize = 16 << 30 } == ["it has 8 GiB of memory, a new machine gets 16 GiB"])
        #expect(reasons { $0.machine.diskSize = 128 << 30 } == ["its disk is 64 GiB, a new machine gets 128 GiB"])
        #expect(
            reasons { $0.machine.display = DisplaySpec(width: 2560, height: 1600, scale: 2) } == [
                "its display is 2880 x 1800 at scale 2, a new machine gets 2560 x 1600 at scale 2"
            ])

        let old = base.staleness(
            against: Self.inputs, observed: Self.observed(base), now: Self.madeAt.addingTimeInterval(31 * 86_400))
        #expect(old == ["it was made 31 days ago, on 2026-10-14, and lasts 30"])
        #expect(
            base.staleness(
                against: Self.inputs, observed: Self.observed(base), now: Self.madeAt.addingTimeInterval(29 * 86_400)
            ).isEmpty)

        var started = Self.observed(base)
        started.files["disk.img"]?.modified = Self.madeAt.addingTimeInterval(60)
        let name = base.name
        #expect(
            base.staleness(against: Self.inputs, observed: started, now: now) == [
                "\(name) was started, written or compacted since it was made"
            ])
        var snapshotted = Self.observed(base)
        snapshotted.snapshots = ["copied"]
        #expect(base.staleness(against: Self.inputs, observed: snapshotted, now: now) == ["it has snapshots: copied"])
        var reflashed = Self.observed(base)
        reflashed.firmwareCode = "c0ffee00" + String(repeating: "5", count: 56)
        #expect(
            base.staleness(against: Self.inputs, observed: reflashed, now: now) == [
                "its firmware.fd (sha256 c0ffee00) changed since it was made"
            ])
        var edited = Self.observed(base)
        edited.machine.cpuCount = 6
        #expect(
            base.staleness(against: Self.inputs, observed: edited, now: now) == [
                "it has 6 CPUs, a new machine gets 4", "its config.json changed since it was made",
            ])
        // A base made before ADR-0096 has no processor in its config.json, and one renamed by hand another.
        #expect(Manifest.Machine.windows.processor == .standard)
        var older = Self.observed(base)
        older.machine.processor = nil
        #expect(
            base.staleness(against: Self.inputs, observed: older, now: now) == [
                "its processor is none, a new machine gets OSMates Virtual CPU by OSMates, 3072 MHz, ID 610F0000",
                "its config.json changed since it was made",
            ])
        var renamed = Self.observed(base)
        renamed.machine.processor?.name = "Lab CPU"
        #expect(
            base.staleness(against: Self.inputs, observed: renamed, now: now) == [
                "its processor is Lab CPU by OSMates, 3072 MHz, ID 610F0000, a new machine gets OSMates Virtual CPU "
                    + "by OSMates, 3072 MHz, ID 610F0000",
                "its config.json changed since it was made",
            ])
        // Both files edited by hand with the standard processor: fresh again.
        var unedited = base
        unedited.inputs.machine.processor = nil
        var olderObserved = Self.observed(unedited)
        #expect(unedited.staleness(against: Self.inputs, observed: olderObserved, now: now).count == 1)
        olderObserved.machine.processor = .standard
        unedited.inputs.machine.processor = .standard
        #expect(unedited.staleness(against: Self.inputs, observed: olderObserved, now: now).isEmpty)
        var unlisted = Self.observed(base)
        unlisted.isListed = false
        #expect(
            base.staleness(against: Self.inputs, observed: unlisted, now: now) == [
                "the tree cannot read \(name)'s bundle: a format changed"
            ])
        var marked = base
        marked.hardwareChanged = Manifest.HardwareChange(
            seenAt: Self.madeAt, tree: "abc1234+", lines: ["+USB|USB\\VID_1B36&PID_000D|", "-Audio|PCI\\X|"])
        #expect(
            marked.staleness(against: Self.inputs, observed: Self.observed(base), now: now) == [
                "a run at abc1234+ on 2026-10-14 saw other devices: +USB|USB\\VID_1B36&PID_000D|, -Audio|PCI\\X|"
            ])

        let unreadable = #expect(throws: Manifest.Unreadable.self) { try Manifest.decode(Data("{".utf8)) }
        #expect(unreadable?.description.contains("is unreadable") == true)
    }

    // IntegrationBaseTests covers the choice; this is the Windows inputs' name going into it.
    @Test func choosesABase() {
        let name = Manifest.name(for: Self.inputs)
        #expect(Manifest.choice(for: Self.inputs, among: []) == .make(name, replacing: false))
        let fresh = Manifest.Candidate(name: name, inputs: Self.inputs, reasons: [])
        #expect(Manifest.choice(for: Self.inputs, among: [fresh]) == .reuse(name))
        let marked = Manifest.Candidate(name: name, inputs: Self.inputs, reasons: ["other devices"])
        #expect(Manifest.choice(for: Self.inputs, among: [marked]) == .make(name, replacing: true))
    }

    @Test func comparesDevicesWithoutSerials() {
        let base = [
            "System|ACPI\\ACPI0007|", "System|ACPI\\ACPI0007|", "Net|PCI\\VEN_1AF4&DEV_1041|PCI bus 0, device 2",
            "USB|USB\\ROOT_HUB30|",
        ]
        let reordered = [base[3], base[0], base[2], base[1]]
        #expect(Manifest.deviceDifference(base, reordered).isEmpty)

        let other = [base[0], base[1], base[2], "Media|PCI\\VEN_1AF4&DEV_1059|PCI bus 0, device 7"]
        #expect(
            Manifest.deviceDifference(base, other) == [
                "+Media|PCI\\VEN_1AF4&DEV_1059|PCI bus 0, device 7", "-USB|USB\\ROOT_HUB30|",
            ])
        #expect(Manifest.deviceDifference(base, Array(base.dropFirst())) == ["-System|ACPI\\ACPI0007|"])
    }

    @Test func namesABaseAfterItsInputs() throws {
        let name = Manifest.name(for: Self.inputs)
        #expect(name.count == 15 && name.hasPrefix("winbase-") && Manifest.isBaseName(name))
        #expect(Manifest.name(for: Self.inputs) == name)
        let changes: [(inout Manifest.Inputs) -> Void] = [
            { $0.iso.name = "Win11_26400.iso" }, { $0.iso.sha256 = String(repeating: "f", count: 64) },
            { $0.firmware.version = "2025.02-9" }, { $0.firmware.sha256 = String(repeating: "e", count: 64) },
            { $0.variableStore = "other" }, { $0.answerDisc = "other" }, { $0.machine.cpuCount = 6 },
            { $0.machine.memorySize = 16 << 30 }, { $0.machine.diskSize = 128 << 30 }, { $0.machine.display = nil },
            { $0.machine.processor = nil },
        ]
        for change in changes {
            var other = Self.inputs
            change(&other)
            #expect(Manifest.name(for: other) != name, "\(other)")
        }
        #expect(!Manifest.isBaseName("winbase-office") && !Manifest.isBaseName("winbase-3F2A9C1"))
        #expect(!Manifest.isBaseName("windev") && !Manifest.isBaseName("winbase-3f2a9c12"))

        var manifest = Self.manifest()
        manifest.hardwareChanged = Manifest.HardwareChange(seenAt: Self.madeAt, tree: "5ffc4b9", lines: ["+a"])
        #expect(try Manifest.decode(manifest.encoded()) == manifest)
    }

    @Test func fingerprintsTheAnswerDisc() throws {
        let pinned = try #require(WindowsSetup.pinned(in: WindowsMediaSamples.microsoft26300))
        let disc = Manifest.AnswerDisc(password: "osmates-integration", scale: 2, windows: pinned)
        #expect(disc.digest == Manifest.AnswerDisc(password: "osmates-integration", scale: 2, windows: pinned).digest)
        #expect(disc.digest.count == 64)

        #expect(Manifest.AnswerDisc(password: "other", scale: 2, windows: pinned).digest != disc.digest)
        #expect(Manifest.AnswerDisc(password: "osmates-integration", scale: 1, windows: pinned).digest != disc.digest)
        // The pinned setup is Pro, the image's language, en-US, the US keyboard and UTC, whatever the Mac is.
        #expect(pinned.edition == "Professional" && pinned.imageIndex == 3 && pinned.language == "en-US")
        #expect(pinned.region == "en-US" && pinned.keyboards == ["0409:00000409"] && pinned.timeZone == "UTC")
        var german = pinned
        german.language = "de-DE"
        #expect(Manifest.AnswerDisc(password: "osmates-integration", scale: 2, windows: german).digest != disc.digest)
        var driver = disc
        driver.drivers[0].files["viogpudo.sys"] = String(repeating: "0", count: 64)
        #expect(driver.digest != disc.digest)
        var option = disc
        option.setup.description = "Setup"
        #expect(option.digest != disc.digest)
        var installer = disc
        installer.installers[0].files["License.txt"] = String(repeating: "0", count: 64)
        #expect(installer.digest != disc.digest)
    }

    // An empty authenticated variable store in a firmware volume of two 64 KiB blocks, as EDK2 formats one; the
    // Secure Boot store takes about 14 KB of the first.
    static func blankStore() -> Data {
        func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
        func guid(_ text: String) -> [UInt8] {
            let b = withUnsafeBytes(of: UUID(uuidString: text)!.uuid, Array.init)
            return [b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + b[8...]
        }
        let block = 0x10000
        var volume = [UInt8](repeating: 0, count: 16) + guid("FFF12B8D-7696-4C8B-A985-2747075B4F50")
        volume += little(UInt64(2 * block)) + Array("_FVH".utf8) + little(UInt32(0x0004_FEFF)) + little(UInt16(72))
        volume += [0, 0, 0, 0, 0, 2] + little(UInt32(2)) + little(UInt32(block)) + little(UInt64(0))
        volume += guid("AAF32C78-947B-439A-A180-2E144EC37792") + little(UInt32(block - 72)) + [0x5A, 0xFE]
        volume += [UInt8](repeating: 0, count: 6)
        volume += [UInt8](repeating: 0xFF, count: block - volume.count)
        return Data(volume + [UInt8](repeating: 0xA5, count: block))
    }

    @Test func fingerprintsTheVariableStore() throws {
        let template = Self.blankStore()
        let digest = try Manifest.variableStoreDigest(template: template)
        #expect(digest.count == 64)
        #expect(try Manifest.variableStoreDigest(template: template) == digest)
        #expect(digest != SHA256.hash(data: template).map { String(format: "%02x", $0) }.joined())
    }

    @Test(.timeLimit(.minutes(1))) func endsTheRunAtAThrow() async {
        let base = Self.manifest()
        let planned = Plan.plan(Self.steps, mode: .base, selection: nil, settings: [], madeTheMachine: true, base: base)
        var ran: [String] = []
        var reported: [Int] = []
        let results = await Plan.results(
            of: planned,
            running: { index in
                let id = planned[index].step.id
                ran.append(id)
                switch id {
                case "first-desktop": return Plan.Outcome(issues: 1, notes: ["no first start"], seconds: 1)
                case "agent": return Plan.Outcome(issues: 1, threw: true, seconds: 2)
                default: return Plan.Outcome(seconds: 60)
                }
            },
            reporting: { _, index in reported.append(index) })

        typealias Result = Plan.Report.StepResult
        #expect(ran == ["store", "first-desktop", "agent"])
        #expect(reported == Array(planned.indices))
        #expect(
            results == [
                Result(
                    id: "install", result: .skipped,
                    reason: "\(base.name) is not a fresh install; its install checks passed on 2026-10-14 at 5ffc4b9"),
                Result(id: "store", result: .passed, seconds: 60),
                Result(id: "first-desktop", result: .failed, reason: "no first start", seconds: 1, issues: 1),
                Result(id: "agent", result: .failed, seconds: 2, issues: 1),
                Result(id: "disk", result: .skipped, reason: "OSMATES_FIO_MSI is not set"),
                Result(id: "clipboard", result: .notRun, reason: "step agent threw"),
            ])

        let chosen = Plan.plan(
            Self.steps, mode: .machine, selection: ["agent", "clipboard"], settings: [], madeTheMachine: false,
            base: base)
        let afterAThrow = await Plan.results(of: chosen) { _ in Plan.Outcome(issues: 1, threw: true) }
        #expect(afterAThrow.map(\.result) == [.skipped, .notSelected, .notSelected, .failed, .notSelected, .notRun])
    }

    @Test func restartsAnOldWorker() {
        let built = Self.madeAt
        let before = built.addingTimeInterval(-60)
        #expect(Plan.restartsTheWorker(state: .running, workerStarted: before, built: built))
        #expect(Plan.restartsTheWorker(state: .paused, workerStarted: before, built: built))
        #expect(!Plan.restartsTheWorker(state: .running, workerStarted: built.addingTimeInterval(60), built: built))
        // A stopped machine keeps its last worker's identifier, whose process is gone or another's.
        #expect(!Plan.restartsTheWorker(state: .stopped, workerStarted: before, built: built))
        #expect(!Plan.restartsTheWorker(state: .failed, workerStarted: before, built: built))
        #expect(!Plan.restartsTheWorker(state: .running, workerStarted: nil, built: built))
    }

    // One guest at a time, but for the two disk steps whose check is the machine's writes while a copy boots.
    @Test func runsOneGuestAtATime() throws {
        #expect(Plan.steps.filter { $0.secondGuest != nil }.map(\.id) == ["disk-clone-boot", "disk-desktop-run"])
        #expect(try #require(Plan.steps.first { $0.id == "desktop-run" }) == Plan.Step("desktop-run", needs: [.agent]))
        let plain = try #require(Plan.steps.first { $0.id == "clone" })
        let beside = try #require(Plan.steps.first { $0.id == "disk-clone-boot" })
        let run = "it-win-ab12cd"
        let others: [(String, VirtualMachineState)] = ["windev", "winbase-dd8add0", "\(run)x", "it-win-ab"].map {
            ($0, .running)
        }
        func inTheWay(
            _ starting: String?, _ machines: [(String, VirtualMachineState)], _ step: Plan.Step?
        ) -> [String] {
            let listed = (machines + others).map { VirtualMachineStatus(id: VirtualMachineID(), name: $0, state: $1) }
            return Plan.machinesInTheWay(of: starting, run: run, among: listed, step: step)
        }

        #expect(inTheWay(run, [], plain).isEmpty)
        #expect(inTheWay(run, [(run, .running)], nil).isEmpty)
        #expect(inTheWay("\(run)-clone", [(run, .running)], plain) == [run])
        #expect(inTheWay(nil, [(run, .running)], plain) == [run])
        #expect(
            inTheWay("\(run)-loop-b", [("\(run)-loop-a", .running), (run, .running)], plain) == [run, "\(run)-loop-a"])
        #expect(inTheWay(run, [("\(run)-forced", .running)], nil) == ["\(run)-forced"])

        // Up is anything but stopped or failed: a kept failed loop-a is not in the way.
        for state in [VirtualMachineState.starting, .running, .paused, .stopping] {
            #expect(inTheWay("\(run)-clone", [(run, state)], plain) == [run], "\(state)")
        }
        for state in [VirtualMachineState.stopped, .failed] {
            #expect(inTheWay("\(run)-loop-b", [(run, state), ("\(run)-loop-a", state)], plain).isEmpty, "\(state)")
        }

        // A step's end, as the runner checks it: `osmates run`'s clone still stopping is in the way.
        #expect(inTheWay(run, [(run, .running), ("\(run)-run-7184ac00", .stopping)], nil) == ["\(run)-run-7184ac00"])
        // memory-snapshot's revert stops the machine's worker and starts another for it: still the run's own machine.
        for state in [VirtualMachineState.stopping, .starting] {
            #expect(inTheWay(run, [(run, state)], nil).isEmpty, "\(state)")
        }

        #expect(inTheWay("\(run)-copy", [(run, .running)], beside).isEmpty)
        #expect(inTheWay(nil, [(run, .running)], beside).isEmpty)
        #expect(inTheWay("\(run)-copy", [(run, .running), ("\(run)-clone", .running)], beside) == ["\(run)-clone"])
        // The run's machine never starts beside another of its machines, whatever the step.
        #expect(inTheWay(run, [("\(run)-copy", .running)], beside) == ["\(run)-copy"])
    }

    @Test func writesTheStepLines() {
        typealias Report = Plan.Report
        let base = Self.manifest()
        let media = Self.inputs.iso
        #expect(
            Report.header(
                mode: .iso, machine: "it-win-ab12cd", iso: media, base: nil, cloneSeconds: nil, running: 29, of: 29)
                == "Windows: installing from Win11_26300_Arm64.iso (sha256 1a2b3c4d) as it-win-ab12cd; 29 steps.")
        #expect(
            Report.header(
                mode: .base, machine: "it-win-ab12cd", iso: media, base: base, cloneSeconds: 2.2, running: 28, of: 29)
                == "Windows: on it-win-ab12cd, a clone of \(base.name) made 2026-10-14 09:12 UTC from "
                + "Win11_26300_Arm64.iso (sha256 1a2b3c4d) at 5ffc4b9, cloned in 2 s; 28 of 29 steps. Not a fresh "
                + "install: the last run of a change installs from the ISO.")
        #expect(
            Report.header(
                mode: .machine, machine: "my-clone", iso: nil, base: base, cloneSeconds: nil, running: 1, of: 29,
                isoChecked: false
            ).hasSuffix("installs from the ISO. The base's ISO was not checked."))

        let report = Report(
            mode: .base, machine: "it-win-ab12cd", base: base.name, iso: media, tree: "5ffc4b9",
            allocatedBytes: 31_200_000_000,
            steps: [
                Report.StepResult(id: "install", result: .skipped, reason: "not a fresh install"),
                Report.StepResult(id: "agent", result: .passed, seconds: 192),
                Report.StepResult(id: "power-supply", result: .passed, reason: "the adapter part needs it", seconds: 5),
                Report.StepResult(id: "clipboard", result: .failed, seconds: 241, issues: 2),
                Report.StepResult(id: "shares", result: .failed, seconds: 1, issues: 1),
                Report.StepResult(id: "disk", result: .skipped, reason: "OSMATES_FIO_MSI is not set"),
                Report.StepResult(id: "click", result: .notSelected),
                Report.StepResult(id: "moved", result: .notRun, reason: "step shares threw"),
                Report.StepResult(id: "long", result: .passed, seconds: 3725),
                Report.StepResult(
                    id: "stops", result: .passed, reason: "sign-in 1 failed: Failed: no one signed in.", seconds: 452),
            ])
        #expect(
            report.lines == [
                "Windows step 1/10 install: skipped: not a fresh install.",
                "Windows step 2/10 agent: passed in 3 min 12 s.",
                "Windows step 3/10 power-supply: passed in 5 s; the adapter part needs it.",
                "Windows step 4/10 clipboard: failed with 2 issues in 4 min 1 s.",
                "Windows step 5/10 shares: failed with 1 issue in 1 s.",
                "Windows step 6/10 disk: skipped: OSMATES_FIO_MSI is not set.",
                "Windows step 7/10 click: not selected.",
                "Windows step 8/10 moved: not run: step shares threw.",
                "Windows step 9/10 long: passed in 1 h 2 min.",
                "Windows step 10/10 stops: passed in 7 min 32 s; sign-in 1 failed: Failed: no one signed in.",
            ])
        #expect(
            report.summary
                == "Windows: 4 passed, 2 failed, 2 skipped, 1 not selected, 1 not run; disk.img holds 31.2 GB.")
        #expect(!report.passed && !report.fresh)
        let clone = Report(
            mode: .machine, machine: "my-clone", base: base.name, iso: nil, tree: "5ffc4b9",
            allocatedBytes: 19_056_443_392, unsharedBytes: 2_097_152_000)
        #expect(clone.summary == "Windows: no steps; disk.img holds 19.1 GB, 2.1 GB of it shared with no other file.")
        #expect(
            Manifest.staleLine("winbase-3f2a9c1", ["the answer disc differs", "it has snapshots: copied"])
                == "winbase-3f2a9c1 is stale for this tree: the answer disc differs; it has snapshots: copied. "
                + "Run make windows-base.")
    }
}
