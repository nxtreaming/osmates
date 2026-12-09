import Foundation
import OSMatesDomain

// The Windows suite's named steps, how a run picks them and what it prints (ADR-0055).
public enum WindowsSuitePlan {
    public enum Kind: Hashable, Sendable {
        // Only the machine `vm create` has just made from the ISO shows it.
        case install
        case anyMachine
    }

    public enum Need: Hashable, Sendable {
        // A machine this run made and nobody has started.
        case firstStart
        case agent
        case desktop
        case bitLocker
        // The disk in more than `fragmentedExtents` pieces; the runner fragments it on the host as disk-fragment does
        // when it is not.
        case fragmentedDisk
    }

    public enum Mode: String, Codable, Hashable, Sendable {
        case iso
        case base
        case machine
    }

    public struct Step: Hashable, Sendable {
        public var id: String
        public var kind: Kind
        public var needs: [Need]
        // The environment variable without which the step is skipped.
        public var setting: String?
        // What the windows of a step that copies or deletes the running machine's disk hold its writes to (ADR-0053).
        public var writes: DiskStepBounds?
        // The modes whose runs take the step unless OSMATES_WINDOWS_STEPS names it; nil for all.
        public var modes: Set<Mode>?
        // Why the step starts another machine while the run's own runs; nil keeps one guest at a time.
        public var secondGuest: String?

        public init(
            _ id: String, kind: Kind = .anyMachine, needs: [Need] = [], setting: String? = nil,
            writes: DiskStepBounds? = nil, modes: Set<Mode>? = nil, secondGuest: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.needs = needs
            self.setting = setting
            self.writes = writes
            self.modes = modes
            self.secondGuest = secondGuest
        }
    }

    // Only install needs a fresh install; every other step runs alone and again on the same machine.
    public static let steps = [
        Step("install", kind: .install),
        Step("secure-boot-store"),
        Step("first-desktop", needs: [.firstStart]),
        Step("agent", needs: [.agent]),
        // The installed agent's version resource and signature, and Defender's and Code Integrity's view of it
        // (ADR-0089).
        Step("agent-file", needs: [.agent]),
        Step("network", needs: [.agent]),
        Step("ssh", needs: [.agent]),
        // TCP and UDP from the Mac's 127.0.0.1 and ::1 to the guest's loopback through the agent (ADR-0084).
        Step("forwards", needs: [.agent]),
        // An allowlist, blocked and open on the running machine, all through the filter (ADR-0086).
        Step("egress", needs: [.agent]),
        // The Mac's .1 and LAN services in Open and through a host rule, never through a range (ADR-0153).
        Step("host-loopback", needs: [.agent]),
        Step("smbios", needs: [.agent]),
        Step("processors", needs: [.agent]),
        Step("clock", needs: [.agent]),
        Step("device-ids", needs: [.agent]),
        // The app's driver set at a cold start after a snapshot, and with --install-drivers, before the agent
        // serves; no pass after a restart (ADR-0114).
        Step("windows-drivers", needs: [.agent]),
        Step("file-copy", needs: [.agent]),
        // A repository in and its changes out as a patch, links as files the account owns, and `git status`
        // as the account at the screen (ADR-0082).
        Step("workspace", needs: [.desktop]),
        Step("agent-update", needs: [.agent], setting: "OSMATES_AGENT_VARIANT"),
        // A program outlives 45 s of a held agent, and exec answers while the agent's service is stopped (ADR-0071).
        Step("agent-silence", needs: [.agent]),
        Step("agent-down", needs: [.agent]),
        Step("stops", needs: [.desktop]),
        // The guest part of `osmates diagnostics` holds the 1074 of the step's own stop (ADR-0100).
        Step("diagnostics", needs: [.agent]),
        // 20 restarts, about 7 minutes.
        Step("restarts", needs: [.agent], modes: [.iso]),
        Step("power-supply", needs: [.agent]),
        Step("secure-boot", needs: [.desktop]),
        Step("display", needs: [.desktop]),
        // Direct3D 9Ex, 11 and 12 on WARP, dxdiag, WebView2 in WPF and Edge on the DevTools Protocol's browser
        // target, and OpenGL of x64 and Arm64 programs before and after Microsoft's Compatibility Pack (ADR-0114).
        Step("graphics", needs: [.desktop], setting: "OSMATES_GRAPHICS_PROBES"),
        // The GPU disabled in the guest falls back to the firmware framebuffer, and comes back (ADR-0114).
        Step("display-fallback", needs: [.desktop]),
        // A start without the virtio GPU, on Basic Display at 1024x768, then one with it (ADR-0114).
        Step("basic-display", needs: [.desktop]),
        // Tones both ways through the USB audio device, the switches and a suspend, then Core Audio (ADR-0099).
        Step("sound", needs: [.desktop]),
        // The empty DVD drive, a disc in, changed, ejected by Explorer and by the Mac, locked, reverted to and
        // suspended with, and a link in its place (ADR-0152).
        Step("disc", needs: [.desktop]),
        Step("pause", needs: [.agent]),
        Step("activity", needs: [.agent]),
        // Five feigned sleeps of the Mac, the last after the default route went, keep-awake, and a stop through
        // a hold (ADR-0109).
        Step("host-sleep", needs: [.agent]),
        Step("desktop-programs", needs: [.desktop]),
        // Stops the machine before its throwaway clone starts, so it needs no desktop of its own.
        Step("desktop-run", needs: [.agent]),
        Step("paste", needs: [.desktop]),
        // The trail of the clone's copy, throwaway run and paste, and of a password and an agent's clipboard text
        // (ADR-0098).
        Step("audit", needs: [.desktop]),
        // Notepad driven by an agent with recording on, then the export, then a session recorded with video (ADR-0101).
        Step("recording", needs: [.desktop]),
        Step("clipboard", needs: [.desktop]),
        Step("elements", needs: [.desktop]),
        // A window title, the clipboard, output and a file with a byte order mark the guest made, read through
        // `osmates mcp` marked and bounded (ADR-0102).
        Step("guest-data", needs: [.desktop]),
        Step("shares", needs: [.desktop]),
        Step("shares-reads", needs: [.agent]),
        // A Mac edit reaches a watcher in Windows within a second, and keeps its time (ADR-0082).
        Step("share-events", needs: [.agent]),
        // A writable share's hook, .git/config and editor tasks the guest changed are told at the stop, a regular file
        // and a read-only share are not (ADR-0168). It stops the machine.
        Step("share-watch", needs: [.agent]),
        Step("click", needs: [.desktop]),
        // The tablet's wheel in parts of a notch, through WH_MOUSE_LL (ADR-0113).
        Step("wheel", needs: [.desktop]),
        Step("keyboard-wake", needs: [.desktop]),
        Step("typing", needs: [.desktop]),
        // Keys after a minute without one, on the desktop and at the sign-in screen's password box.
        Step("idle-keys", needs: [.desktop]),
        Step("throughput", needs: [.agent]),
        Step("disk", needs: [.agent], setting: "OSMATES_FIO_MSI"),
        // 5 GiB written on C: and freed (ADR-0075).
        Step("trim", needs: [.agent]),
        Step("disk-fragment", needs: [.agent]),
        Step("disk-snapshot", needs: [.fragmentedDisk, .desktop], writes: .held),
        Step("disk-clone", needs: [.fragmentedDisk, .desktop], writes: .held),
        Step(
            "disk-clone-boot", needs: [.fragmentedDisk, .desktop], writes: .booting,
            secondGuest: "its check is the machine's writes while its copy's guest boots"),
        Step("disk-clone-delete", needs: [.fragmentedDisk, .desktop], writes: DiskStepBounds.held.deleting),
        Step(
            "disk-desktop-run", needs: [.fragmentedDisk, .desktop], writes: DiskStepBounds.booting.deleting,
            secondGuest: "its check is the machine's writes while `osmates run` boots its clone and deletes it"),
        Step("disk-snapshot-delete", needs: [.fragmentedDisk, .desktop], writes: DiskStepBounds.held.deleting),
        Step("disk-compact", needs: [.fragmentedDisk, .agent]),
        Step("restart-loop", needs: [.agent]),
        Step("bitlocker", needs: [.agent]),
        // Another trixie build put in by hand, then `vm update-firmware` from it with BitLocker on: the drive unlocks,
        // PCR 7's variables keep their bytes, a revert brings the old build back, and a second update works (ADR-0172).
        Step("firmware-update", needs: [.bitLocker, .agent], setting: "OSMATES_EDK2_OTHER"),
        // Grown by 8 GiB while stopped, WinRE made again at the end and C: extended, BitLocker on (ADR-0088).
        Step("disk-grow", needs: [.bitLocker, .desktop]),
        Step("keyboard-layouts", needs: [.desktop]),
        // Text on the KeyRecorder's French layout, then US, and what auto pastes (ADR-0115).
        Step("typing-layouts", needs: [.desktop], modes: [.base, .machine]),
        Step("lock-and-sign-out", needs: [.desktop]),
        Step("power-button", needs: [.agent]),
        Step("snapshot-revert", needs: [.agent]),
        // A snapshot with memory and its revert (ADR-0064).
        Step("memory-snapshot", needs: [.desktop]),
        // 50 snapshots with memory and reverts of an 8 GiB machine, 35 to 50 minutes, only when named (ADR-0064).
        Step("memory-snapshot-loop", needs: [.desktop], modes: []),
        // The account at the screen asks for a snapshot, a revert and a restart with osmates-agent host
        // (ADR-0131).
        Step("guest-requests", needs: [.desktop]),
        // A suspend, a restart of osmatesd and a resume with Notepad's text, then the worker's quit (ADR-0064).
        Step("suspend", needs: [.desktop]),
        // A running snapshot's screen, an agent session undone, and hardware changed while stopped (ADR-0079).
        Step("settings-and-session", needs: [.desktop]),
        Step("clone", needs: [.agent]),
        Step("keyboard-bugcheck", needs: [.agent]),
        Step("moved-bundle", needs: [.bitLocker]),
        // A Debug worker's apps-only view with Notepad and File Explorer, through its check channel, only when named
        // (ADR-0249 point 16).
        Step("apps-only", needs: [.desktop], modes: []),
        // A machine of its own from OSMATES_WINDOWS_ISO with Education, en-DE, only French and the
        // Mac's zone, made while the run's machine is stopped and deleted after, only when named (ADR-0115).
        Step("install-choices", modes: []),
        // Stages a cumulative update, so it runs from the ISO, and from a base when OSMATES_WINDOWS_STEPS names it, as
        // a change to the stop path, the answer file or the agent's power methods does (ADR-0060).
        Step("servicing-stop", needs: [.agent], setting: "OSMATES_WINDOWS_UPDATE", modes: [.iso]),
    ]

    // Disk steps use more fragments than this (ADR-0053), exceeding what a Windows disk reaches without
    // disk-fragment's rewrites, 170,320 for the base and 334,613 for a copy of windev, and less than they leave, 704,343
    // to 971,771.
    public static let fragmentedExtents = 400_000

    public struct UnknownStep: Error, Hashable, CustomStringConvertible {
        public var name: String
        public var ids: [String]

        public var description: String {
            "no step \(name); the steps are: \(ids.joined(separator: ", "))"
        }
    }

    public struct ReversedRange: Error, Hashable, CustomStringConvertible {
        public var first: String
        public var last: String

        public var description: String {
            "\(first) comes after \(last); write \(last)...\(first)"
        }
    }

    // OSMATES_WINDOWS_STEPS: ids, `a...b`, `a...` and `...b`, comma separated. The steps come in the table's order,
    // once each.
    public static func select(_ selection: String, from ids: [String]) throws -> [String] {
        let items = selection.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            !$0.isEmpty
        }
        guard !items.isEmpty else { return ids }
        func index(of name: Substring) throws -> Int {
            guard let index = ids.firstIndex(of: String(name)) else {
                throw UnknownStep(name: String(name), ids: ids)
            }
            return index
        }
        var chosen = Set<Int>()
        for item in items {
            guard let range = item.range(of: "...") else {
                chosen.insert(try index(of: Substring(item)))
                continue
            }
            let (from, to) = (item[..<range.lowerBound], item[range.upperBound...])
            let first = from.isEmpty ? 0 : try index(of: from)
            let last = to.isEmpty ? ids.count - 1 : try index(of: to)
            guard first <= last else { throw ReversedRange(first: ids[first], last: ids[last]) }
            chosen.formUnion(first...last)
        }
        return chosen.sorted().map { ids[$0] }
    }

    public enum Decision: Hashable, Sendable {
        case run
        case skipped(String)
        case notSelected
    }

    public struct Planned: Hashable, Sendable {
        public var step: Step
        public var decision: Decision
    }

    // `selection` nil is the mode's default: every step, but on a kept machine only those that need a first start
    // when this run made it. `install` runs first from the ISO whatever is selected, and is skipped on a clone.
    public static func plan(
        _ steps: [Step], mode: Mode, selection: [String]?, settings: Set<String>, madeTheMachine: Bool,
        base: WindowsBaseManifest? = nil
    ) -> [Planned] {
        steps.map { step in
            if step.kind == .install {
                return Planned(step: step, decision: mode == .iso ? .run : .skipped(notFresh(base)))
            }
            let selected =
                selection?.contains(step.id)
                ?? (mode != .machine || madeTheMachine || !step.needs.contains(.firstStart))
            guard selected else { return Planned(step: step, decision: .notSelected) }
            if selection == nil, let modes = step.modes, !modes.contains(mode) {
                let when = modes.isEmpty ? "only" : "from the ISO, or"
                return Planned(step: step, decision: .skipped("it runs \(when) when OSMATES_WINDOWS_STEPS names it"))
            }
            if let setting = step.setting, !settings.contains(setting) {
                return Planned(step: step, decision: .skipped("\(setting) is not set"))
            }
            return Planned(step: step, decision: .run)
        }
    }

    // A kept machine's worker that runs code older than the build. The daemon keeps a stopped machine's last worker,
    // and a worker that has exited has no start.
    public static func restartsTheWorker(state: VirtualMachineState, workerStarted: Date?, built: Date) -> Bool {
        guard !state.isFinal, let workerStarted else { return false }
        return workerStarted < built
    }

    // `starting` nil is a machine the run does not name, such as `osmates run`'s clone.
    public static func machinesInTheWay(
        of starting: String?, run machine: String, among machines: [VirtualMachineStatus], step: Step?
    ) -> [String] {
        let beside = starting != machine && step?.secondGuest != nil
        return machines.filter { status in
            guard !status.state.isFinal, status.name != starting,
                status.name == machine || status.name.hasPrefix("\(machine)-")
            else { return false }
            return !(beside && status.name == machine)
        }.map(\.name).sorted()
    }

    static func notFresh(_ base: WindowsBaseManifest?) -> String {
        guard let base else { return "the machine is not a fresh install" }
        let day = IntegrationBase.day(base.madeAt)
        return "\(base.name) is not a fresh install; its install checks passed on \(day) at \(base.tree)"
    }

    public struct Outcome: Hashable, Sendable {
        public var issues: Int
        public var threw: Bool
        public var notes: [String]
        public var seconds: Double

        public init(issues: Int = 0, threw: Bool = false, notes: [String] = [], seconds: Double = 0) {
            self.issues = issues
            self.threw = threw
            self.notes = notes
            self.seconds = seconds
        }
    }

    // Runs the planned steps in order and hands each result to `reporting` as it comes. A step that throws fails, and
    // the steps after it that would run are not run.
    public static func results(
        of planned: [Planned], running: (Int) async -> Outcome,
        reporting: (Report.StepResult, Int) -> Void = { _, _ in }
    ) async -> [Report.StepResult] {
        var results: [Report.StepResult] = []
        var thrower: String?
        for (index, item) in planned.enumerated() {
            let id = item.step.id
            let result: Report.StepResult
            switch (item.decision, thrower) {
            case (.notSelected, _):
                result = Report.StepResult(id: id, result: .notSelected)
            case (.skipped(let reason), _):
                result = Report.StepResult(id: id, result: .skipped, reason: reason)
            case (.run, let thrower?):
                result = Report.StepResult(id: id, result: .notRun, reason: "step \(thrower) threw")
            case (.run, nil):
                let outcome = await running(index)
                if outcome.threw {
                    thrower = id
                }
                result = Report.StepResult(
                    id: id, result: outcome.issues == 0 && !outcome.threw ? .passed : .failed,
                    reason: outcome.notes.isEmpty ? nil : outcome.notes.joined(separator: "; "),
                    seconds: outcome.seconds, issues: outcome.issues)
            }
            results.append(result)
            reporting(result, index)
        }
        return results
    }

    // What one run did, which the runner prints and attaches as windows-run-<machine>.json.
    public struct Report: Codable, Hashable, Sendable {
        public enum Result: String, Codable, Hashable, Sendable {
            case passed, failed, skipped, notSelected, notRun
        }

        public struct StepResult: Codable, Hashable, Sendable {
            public var id: String
            public var result: Result
            public var reason: String?
            public var seconds: Double?
            public var issues: Int

            public init(id: String, result: Result, reason: String? = nil, seconds: Double? = nil, issues: Int = 0) {
                self.id = id
                self.result = result
                self.reason = reason
                self.seconds = seconds
                self.issues = issues
            }
        }

        public struct Preparation: Codable, Hashable, Sendable {
            public var cloneSeconds: Double?

            public init(cloneSeconds: Double?) {
                self.cloneSeconds = cloneSeconds
            }
        }

        public var mode: Mode
        public var machine: String
        public var base: String?
        public var iso: WindowsBaseManifest.Media?
        public var tree: String
        public var fresh: Bool
        public var hardware: String?
        public var allocatedBytes: UInt64?
        // The blocks disk.img shares with no other file, neither its base nor a snapshot.
        public var unsharedBytes: UInt64?
        public var steps: [StepResult]
        public var prepare: Preparation

        public init(
            mode: Mode, machine: String, base: String?, iso: WindowsBaseManifest.Media?, tree: String,
            hardware: String? = nil, allocatedBytes: UInt64? = nil, unsharedBytes: UInt64? = nil,
            steps: [StepResult] = [], prepare: Preparation = Preparation(cloneSeconds: nil)
        ) {
            self.mode = mode
            self.machine = machine
            self.base = base
            self.iso = iso
            self.tree = tree
            fresh = mode == .iso
            self.hardware = hardware
            self.allocatedBytes = allocatedBytes
            self.unsharedBytes = unsharedBytes
            self.steps = steps
            self.prepare = prepare
        }

        public func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }

        // `base` is the clone's origin; `isoChecked` false when the run had no ISO to check the base against.
        public static func header(
            mode: Mode, machine: String, iso: WindowsBaseManifest.Media?, base: WindowsBaseManifest?,
            cloneSeconds: Double?, running: Int, of total: Int, isoChecked: Bool = true
        ) -> String {
            let steps = running == total ? "\(total) steps" : "\(running) of \(total) steps"
            guard mode != .iso, let base else {
                let media = iso.map { "\($0.name) (sha256 \($0.sha256.prefix(8)))" } ?? "the ISO"
                return "Windows: installing from \(media) as \(machine); \(steps)."
            }
            let origin = base.inputs.iso
            let made = IntegrationBase.minute(base.madeAt)
            let cloned = cloneSeconds.map { ", cloned in \(IntegrationBase.duration($0))" } ?? ""
            let unchecked = isoChecked ? "" : " The base's ISO was not checked."
            return "Windows: on \(machine), a \(mode == .machine ? "kept " : "")clone of \(base.name) made "
                + "\(made) from \(origin.name) (sha256 \(origin.sha256.prefix(8))) at \(base.tree)"
                + "\(cloned); \(steps). Not a fresh install: the last run of a change installs from the ISO."
                + unchecked
        }

        public static func line(for step: StepResult, at index: Int, of total: Int) -> String {
            let head = "Windows step \(index)/\(total) \(step.id): "
            let took = step.seconds.map { " in \(IntegrationBase.duration($0))" } ?? ""
            let note = step.reason.map { "; \($0)" } ?? ""
            let text =
                switch step.result {
                case .passed: "passed\(took)\(note)"
                case .failed: "failed with \(step.issues) issue\(step.issues == 1 ? "" : "s")\(took)\(note)"
                case .skipped: "skipped: \(step.reason ?? "no reason")"
                case .notSelected: "not selected"
                case .notRun: "not run: \(step.reason ?? "an earlier step threw")"
                }
            // A note from the guest, such as a failed sign-in's, ends its own sentence.
            return head + text + (text.hasSuffix(".") ? "" : ".")
        }

        public var lines: [String] {
            steps.enumerated().map { Self.line(for: $1, at: $0 + 1, of: steps.count) }
        }

        public var summary: String {
            let counts: [(Result, String)] = [
                (.passed, "passed"), (.failed, "failed"), (.skipped, "skipped"), (.notSelected, "not selected"),
                (.notRun, "not run"),
            ]
            let parts = counts.compactMap { result, word in
                let count = steps.count(where: { $0.result == result })
                return count == 0 ? nil : "\(count) \(word)"
            }
            let size =
                allocatedBytes.map { "; " + IntegrationBase.diskUse(allocated: $0, unshared: unsharedBytes) } ?? ""
            return "Windows: \(parts.isEmpty ? "no steps" : parts.joined(separator: ", "))\(size)."
        }

        public var passed: Bool {
            steps.allSatisfy { $0.result != .failed && $0.result != .notRun }
        }
    }
}
