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
        // Why the step starts another machine while the run's own runs; nil keeps one guest at a time (FX-40).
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
        // RL-08: the installed agent's version resource and signature, and Defender's and Code Integrity's view of it
        // (ADR-0089).
        Step("agent-file", needs: [.agent]),
        Step("network", needs: [.agent]),
        Step("ssh", needs: [.agent]),
        // TCP and UDP from the Mac's 127.0.0.1 and ::1 to the guest's loopback through the agent (ADR-0084).
        Step("forwards", needs: [.agent]),
        Step("smbios", needs: [.agent]),
        Step("processors", needs: [.agent]),
        Step("clock", needs: [.agent]),
        Step("device-ids", needs: [.agent]),
        Step("file-copy", needs: [.agent]),
        // DV-02: a repository in and its changes out as a patch, links as files the account owns, and `git status`
        // as the account at the screen (ADR-0082).
        Step("workspace", needs: [.desktop]),
        Step("agent-update", needs: [.agent], setting: "OSMATES_AGENT_VARIANT"),
        // A program outlives 45 s of a held agent, and exec answers while the agent's service is stopped (ADR-0071).
        Step("agent-silence", needs: [.agent]),
        Step("agent-down", needs: [.agent]),
        Step("stops", needs: [.desktop]),
        // UI-10: the guest part of `osmates diagnostics` holds the 1074 of the step's own stop (ADR-0100).
        Step("diagnostics", needs: [.agent]),
        // FX-10: 20 restarts, about 7 minutes.
        Step("restarts", needs: [.agent], modes: [.iso]),
        Step("power-supply", needs: [.agent]),
        Step("secure-boot", needs: [.desktop]),
        Step("display", needs: [.desktop]),
        // Tones both ways through the USB audio device, the switches and a suspend, then Core Audio (ADR-0099).
        Step("sound", needs: [.desktop]),
        Step("pause", needs: [.agent]),
        Step("activity", needs: [.agent]),
        Step("desktop-programs", needs: [.desktop]),
        // FX-40: stops the machine before its throwaway clone starts, so it needs no desktop of its own.
        Step("desktop-run", needs: [.agent]),
        Step("paste", needs: [.desktop]),
        // The trail of the clone's copy, throwaway run and paste, and of a password and an agent's clipboard text
        // (ADR-0098).
        Step("audit", needs: [.desktop]),
        // Notepad driven by an agent with recording on, then the export, then a session recorded with video (ADR-0101).
        Step("recording", needs: [.desktop]),
        Step("clipboard", needs: [.desktop]),
        Step("elements", needs: [.desktop]),
        // SF-11: a window title, the clipboard, output and a file with a byte order mark the guest made, read through
        // `osmates mcp` marked and bounded (ADR-0102).
        Step("guest-data", needs: [.desktop]),
        Step("shares", needs: [.desktop]),
        Step("shares-reads", needs: [.agent]),
        // DV-02: a Mac edit reaches a watcher in Windows within a second, and keeps its time (ADR-0082).
        Step("share-events", needs: [.agent]),
        Step("click", needs: [.desktop]),
        Step("keyboard-wake", needs: [.desktop]),
        Step("typing", needs: [.desktop]),
        Step("throughput", needs: [.agent]),
        Step("disk", needs: [.agent], setting: "OSMATES_FIO_MSI"),
        // WE-06: 5 GiB written on C: and freed (ADR-0075).
        Step("trim", needs: [.agent]),
        Step("disk-fragment", needs: [.agent]),
        Step("disk-snapshot", needs: [.fragmentedDisk, .desktop], writes: .held),
        Step("disk-clone", needs: [.fragmentedDisk, .desktop], writes: .held),
        Step(
            "disk-clone-boot", needs: [.fragmentedDisk, .desktop], writes: .booting,
            secondGuest: "its check is the machine's writes while its copy's guest boots (FX-21)"),
        Step("disk-clone-delete", needs: [.fragmentedDisk, .desktop], writes: DiskStepBounds.held.deleting),
        Step(
            "disk-desktop-run", needs: [.fragmentedDisk, .desktop], writes: DiskStepBounds.booting.deleting,
            secondGuest: "its check is the machine's writes while `osmates run` boots its clone and deletes it (FX-21)"),
        Step("disk-snapshot-delete", needs: [.fragmentedDisk, .desktop], writes: DiskStepBounds.held.deleting),
        Step("disk-compact", needs: [.fragmentedDisk, .agent]),
        Step("restart-loop", needs: [.agent]),
        Step("bitlocker", needs: [.agent]),
        // ST-01: grown by 8 GiB while stopped, WinRE made again at the end and C: extended, BitLocker on (ADR-0088).
        Step("disk-grow", needs: [.bitLocker, .desktop]),
        Step("keyboard-layouts", needs: [.desktop]),
        Step("lock-and-sign-out", needs: [.desktop]),
        Step("power-button", needs: [.agent]),
        Step("snapshot-revert", needs: [.agent]),
        // A snapshot with memory and its revert (ADR-0064).
        Step("memory-snapshot", needs: [.desktop]),
        // 50 snapshots with memory and reverts of an 8 GiB machine, 35 to 50 minutes, only when named (ADR-0064).
        Step("memory-snapshot-loop", needs: [.desktop], modes: []),
        // A suspend, a restart of osmatesd and a resume with Notepad's text, then the worker's quit (ADR-0064).
        Step("suspend", needs: [.desktop]),
        // A running snapshot's screen, an agent session undone, and hardware changed while stopped (ADR-0079).
        Step("settings-and-session", needs: [.desktop]),
        Step("clone", needs: [.agent]),
        Step("keyboard-bugcheck", needs: [.agent]),
        Step("moved-bundle", needs: [.bitLocker]),
        // Stages a cumulative update, so it runs from the ISO, and from a base when OSMATES_WINDOWS_STEPS names it, as
        // a change to the stop path, the answer file or the agent's power methods does (ADR-0060).
        Step("servicing-stop", needs: [.agent], setting: "OSMATES_WINDOWS_UPDATE", modes: [.iso]),
    ]

    // FX-21's disk steps run on a disk in more pieces than this (ADR-0053): more than a Windows disk reaches without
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

    // FX-40: `starting` nil is a machine the run does not name, such as `osmates run`'s clone.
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

    // Up to three sign-ins, as `osmates run` (ADR-0041): a login screen can lose the keys, and the next Return may only
    // dismiss "The password is incorrect". The failed verification to note before the next, nil to give up.
    public static func signsInAgain(after output: String, attempt: Int) -> String? {
        guard attempt < 3 else { return nil }
        return output.split(whereSeparator: \.isNewline).first { $0.hasPrefix("Failed: ") }.map(String.init)
    }

    static func notFresh(_ base: WindowsBaseManifest?) -> String {
        guard let base else { return "the machine is not a fresh install" }
        return "\(base.name) is not a fresh install; its install checks passed on \(day(base.madeAt)) at \(base.tree)"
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
            let cloned = cloneSeconds.map { ", cloned in \(duration($0))" } ?? ""
            let unchecked = isoChecked ? "" : " The base's ISO was not checked."
            return "Windows: on \(machine), a \(mode == .machine ? "kept " : "")clone of \(base.name) made "
                + "\(minute(base.madeAt)) from \(origin.name) (sha256 \(origin.sha256.prefix(8))) at \(base.tree)"
                + "\(cloned); \(steps). Not a fresh install: the last run of a change installs from the ISO."
                + unchecked
        }

        public static func line(for step: StepResult, at index: Int, of total: Int) -> String {
            let head = "Windows step \(index)/\(total) \(step.id): "
            let took = step.seconds.map { " in \(duration($0))" } ?? ""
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
            let size = allocatedBytes.map { "; " + diskUse(allocated: $0, unshared: unsharedBytes) } ?? ""
            return "Windows: \(parts.isEmpty ? "no steps" : parts.joined(separator: ", "))\(size)."
        }

        public var passed: Bool {
            steps.allSatisfy { $0.result != .failed && $0.result != .notRun }
        }
    }

    public static func duration(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        switch whole {
        case ..<60: return "\(whole) s"
        case ..<3600: return "\(whole / 60) min \(whole % 60) s"
        default: return "\(whole / 3600) h \(whole % 3600 / 60) min"
        }
    }

    public static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1e9)
    }

    // A clone's disk.img counts the blocks it shares with its base. `unshared` is what the clone wrote until a snapshot
    // shares those blocks too, and after one only what it wrote since.
    public static func diskUse(allocated: UInt64, unshared: UInt64?) -> String {
        "disk.img holds \(gigabytes(allocated))"
            + (unshared.map { ", \(gigabytes($0)) of it shared with no other file" } ?? "")
    }

    static func day(_ date: Date) -> String {
        formatted(date, "yyyy-MM-dd")
    }

    static func minute(_ date: Date) -> String {
        formatted(date, "yyyy-MM-dd HH:mm 'UTC'")
    }

    private static func formatted(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
