import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Synchronization
import Testing

struct WindowsStep {
    var info: WindowsSuitePlan.Step
    var run: (WindowsRun) async throws -> Void
}

// What the runner cannot see to before a step; the step fails and the run goes on.
struct UnmetNeed: Error, CustomStringConvertible {
    var description: String
}

// A second of the run's guests, at a start or left by a step, ends the run.
struct SecondGuest: Error, CustomStringConvertible {
    var starting: String
    var running: [String]

    var description: String {
        "\(starting) would start while \(running.joined(separator: " and ")) still runs, and the Windows suite runs one "
            + "guest at a time (ADR-0055 point 11)"
    }
}

struct LeftAGuest: Error, CustomStringConvertible {
    var step: String
    var running: [String]

    var description: String {
        "\(step) left \(running.joined(separator: " and ")) running, and the Windows suite runs one guest at a time "
            + "(ADR-0055 point 11)"
    }
}

// Which step runs, and how many issues each recorded, so that every issue names its step.
final class StepLedger: Sendable {
    private let state = Mutex((current: String?.none, issues: [String: Int]()))

    @TaskLocal static var current: StepLedger?

    func begin(_ id: String) {
        state.withLock { $0.current = id }
    }

    var currentIssueCount: Int {
        state.withLock { state in state.current.map { state.issues[$0] ?? 0 } ?? 0 }
    }

    func end() -> Int {
        state.withLock { state in
            defer { state.current = nil }
            return state.current.map { state.issues[$0] ?? 0 } ?? 0
        }
    }

    func note(_ issue: Issue) -> Issue {
        let step = state.withLock { state -> String? in
            guard let id = state.current else { return nil }
            if issue.isFailure {
                state.issues[id, default: 0] += 1
            }
            return id
        }
        guard let step else { return issue }
        var issue = issue
        issue.comments.append("in step \(step)")
        return issue
    }
}

// The ledger is the test's, and the issue handler captures it, as KeepsFailedMachinesTrait does its machines.
struct NamesItsStepsTrait: TestTrait, TestScoping {
    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        guard testCase != nil else { return try await function() }
        let ledger = StepLedger()
        let naming = IssueHandlingTrait.compactMapIssues { ledger.note($0) }
        try await StepLedger.$current.withValue(ledger) {
            try await naming.provideScope(for: test, testCase: testCase, performing: function)
        }
    }
}

extension Trait where Self == NamesItsStepsTrait {
    static var namesItsSteps: Self { Self() }
}

// One run of the Windows suite, used from the test's task alone.
final class WindowsRun {
    typealias Plan = WindowsSuitePlan

    struct Settings {
        var iso: URL?
        var base: String?
        var machine: String?
        var steps: String?
        var makesABase: Bool

        static var current: Settings {
            Settings(
                iso: IntegrationEnvironment.setting("OSMATES_WINDOWS_ISO").map { URL(filePath: $0) },
                base: IntegrationEnvironment.setting("OSMATES_WINDOWS_BASE"),
                machine: IntegrationEnvironment.setting("OSMATES_WINDOWS_MACHINE"),
                steps: IntegrationEnvironment.setting("OSMATES_WINDOWS_STEPS"),
                makesABase: IntegrationEnvironment.setting("OSMATES_WINDOWS_MAKE_BASE") != nil)
        }

        var isEnabled: Bool { iso != nil || base != nil || machine != nil || makesABase }
        var checksAMachine: Bool { (iso != nil || base != nil || machine != nil) && !makesABase }
    }

    let environment: IntegrationEnvironment
    let mode: Plan.Mode
    let id = UUID().uuidString.prefix(6).lowercased()
    let iso: URL?
    let inputs: WindowsBaseManifest.Inputs?
    private(set) var name: String
    private(set) var base: WindowsBase?
    private(set) var origin: WindowsBaseManifest?
    // As the run first saw it, for its id.
    private(set) var machine: MachineDetails?
    private(set) var madeHere = false
    private(set) var eventsBefore: UInt64 = 0
    private(set) var step: Plan.Step?
    // Every start of the run's machine opens no window, as the release soak's (ADR-0118).
    var windowless = false
    private var madeStamp: WindowsBaseManifest.FileStamp?
    private var cloneSeconds: Double?
    private var hardwareChecked = false
    private var automaticUpdatesOff = false
    private var hardware: String?
    private(set) var notes: [String] = []
    let decoder: JSONDecoder = {
        let decoder = PublishedJSON.decoder()
        return decoder
    }()

    init(
        environment: IntegrationEnvironment, mode: Plan.Mode, iso: URL?, inputs: WindowsBaseManifest.Inputs?,
        name: String? = nil
    ) {
        self.environment = environment
        self.mode = mode
        self.iso = iso
        self.inputs = inputs
        self.name = name ?? "it-win-\(id)"
    }

    // As config.json holds it now: osmatesd and the steps write it while the run goes on.
    func configuration() throws -> MachineConfiguration {
        try MachineConfiguration.decode(Data(contentsOf: try bundle.configuration))
    }

    var bundle: MachineBundle {
        get throws {
            MachineBundle(
                library: WindowsLibrary.folder,
                id: try #require(machine, "\(name) has no configuration: install did not run").id)
        }
    }

    var spec: VirtualMachineSpec {
        get throws { try configuration().spec(in: try bundle) }
    }

    // The firmware version Windows should read: the build config.json records, which an update writes (ADR-0172), else
    // what a creation gets now, or what the base was installed with.
    var firmwareVersion: String? {
        if let recorded = try? configuration().firmware?.version { return recorded }
        return mode == .iso ? inputs?.firmware.version : origin?.inputs.firmware.version
    }

    var isFresh: Bool { mode == .iso }

    func note(_ text: String) {
        notes.append(text)
    }

    func made(_ configuration: MachineDetails) throws {
        machine = configuration
        madeHere = true
        madeStamp = try WindowsLibrary.stamp(of: try bundle.rootDisk)
    }

    // When the installation ended on the Mac's clock: the end of `vm create`'s disk, or of the base's. A kept clone
    // does not say.
    var installedAt: Date? {
        switch mode {
        case .iso: madeStamp?.modified
        case .base: origin?.files["disk.img"]?.modified
        case .machine: nil
        }
    }

    // disk.img is as `vm create` left it or as the clone got it from its base.
    var isUnstarted: Bool {
        get throws {
            let stamp = try WindowsLibrary.stamp(of: try bundle.rootDisk)
            return stamp == (madeHere ? madeStamp : origin?.files["disk.img"])
        }
    }

    // MARK: - Preparing

    // ADR-0057: the serial port IDs a Debug build's worker gives a machine, by its identifier. A killed run leaves
    // them, so a run deletes them before it starts.
    static let testSerialPortIDs = (domain: "com.osmates.OSMates.Worker", key: "TestSerialPortIDs")

    static func prepare(in environment: IntegrationEnvironment) async throws -> WindowsRun {
        _ = try? environment.run(
            URL(filePath: "/usr/bin/defaults"), "delete", testSerialPortIDs.domain, testSerialPortIDs.key)
        let settings = Settings.current
        let mode: Plan.Mode = settings.machine != nil ? .machine : settings.base != nil ? .base : .iso
        if settings.base != nil, settings.iso == nil {
            throw UnmetNeed(
                description: "OSMATES_WINDOWS_BASE needs OSMATES_WINDOWS_ISO: the base is checked against it")
        }
        var inputs: WindowsBaseManifest.Inputs?
        if let iso = settings.iso {
            inputs = try await WindowsLibrary.inputs(iso: iso)
        }
        let run = WindowsRun(
            environment: environment, mode: mode, iso: settings.iso, inputs: inputs, name: settings.machine)
        switch mode {
        case .iso:
            break
        case .base:
            try run.cloneTheBase(settings.base ?? "auto")
        case .machine:
            try await run.takeTheMachine(cloning: settings.base)
        }
        return run
    }

    // A base named, or with `auto` the one that matches this tree; never a stale one.
    func resolveBase(_ requested: String) throws -> (WindowsBase, WindowsBaseManifest, WindowsLibrary) {
        let inputs = try #require(inputs, "OSMATES_WINDOWS_BASE needs OSMATES_WINDOWS_ISO")
        let library = try WindowsLibrary.read(environment)
        if requested == "auto" {
            let candidates = library.candidates(against: inputs, in: environment)
            let found = zip(library.bases, candidates).first {
                $1.inputs == inputs && $1.reasons.isEmpty && !$1.isRunning
            }?.0
            guard let base = found, let manifest = base.readableManifest else {
                let reasons = candidates.map { "\($0.name): \($0.reasons.joined(separator: ", "))" }
                throw UnmetNeed(
                    description: "no base matches this tree and \(inputs.iso.name)"
                        + (reasons.isEmpty ? "" : "; \(reasons.joined(separator: "; "))") + ". Run make windows-base.")
            }
            return (base, manifest, library)
        }
        guard let base = library.base(named: requested), base.listed == nil || base.manifest != nil else {
            throw UnmetNeed(description: "\(requested) is not a base: make windows-base makes one")
        }
        guard !base.isRunning else {
            throw UnmetNeed(description: "\(requested) runs: a base is cloned only while it is stopped and untouched")
        }
        let reasons = library.reasons(base, against: inputs, in: environment)
        guard reasons.isEmpty, let manifest = base.readableManifest else {
            throw UnmetNeed(description: WindowsBaseManifest.staleLine(base.name, reasons))
        }
        return (base, manifest, library)
    }

    func cloneTheBase(_ requested: String) throws {
        let (base, manifest, library) = try resolveBase(requested)
        library.retain(base.name, in: environment)
        try clone(base, manifest)
    }

    // With 3D off, which every Windows machine has by default: the steps suspend it and take snapshots with memory
    // (ADR-0193).
    private func clone(_ base: WindowsBase, _ manifest: WindowsBaseManifest) throws {
        let started = ContinuousClock.now
        let output = try environment.run(
            environment.cli, "vm", "clone", base.name, name, "--clipboard", "off", "--json")
        cloneSeconds = (ContinuousClock.now - started).seconds
        _ = try environment.run(environment.cli, "vm", "set", name, "--no-3d")
        var machine = try decoder.decode(MachineDetails.self, from: Data(output.utf8))
        machine.acceleratedGraphics = false
        try made(machine)
        self.base = base
        origin = manifest
    }

    // A kept clone of a listed base, cloned first when a base is named too. A running one restarts when its worker
    // predates the build.
    func takeTheMachine(cloning requested: String?) async throws {
        let library = try WindowsLibrary.read(environment)
        guard let listed = library.listing.machines.first(where: { $0.status.name == name }) else {
            guard let requested else {
                throw UnmetNeed(
                    description: "there is no machine \(name): set OSMATES_WINDOWS_BASE too to clone a base as it")
            }
            let (base, manifest, library) = try resolveBase(requested)
            library.retain(base.name, in: environment)
            try clone(base, manifest)
            return
        }
        guard let configuration = listed.configuration, configuration.operatingSystem == .windows,
            let origin = configuration.origin, WindowsBaseManifest.isBaseName(origin.name)
        else {
            throw UnmetNeed(
                description: "\(name) is not a clone of a base made by make windows-base; the steps turn BitLocker on, "
                    + "bugcheck Windows and move its bundle")
        }
        guard let base = library.base(withID: origin.machine), let manifest = base.readableManifest else {
            throw UnmetNeed(description: "\(name)'s base \(origin.name) is gone: delete \(name) and clone it again")
        }
        machine = configuration
        self.base = base
        self.origin = manifest
        // Without the ISO the base's own stands for it, so every other input is still checked.
        let current = if let inputs { inputs } else { try await WindowsLibrary.inputs(iso: manifest.inputs.iso) }
        let reasons = library.reasons(base, against: current, in: environment)
        if !reasons.isEmpty {
            print("Windows: \(WindowsBaseManifest.staleLine(base.name, reasons))")
        }
        eventsBefore = try environment.lastEvent(of: name)
        let status = listed.status
        if Plan.restartsTheWorker(
            state: status.state, workerStarted: status.workerProcessIdentifier.flatMap(IntegrationEnvironment.started),
            built: try environment.workerBuilt())
        {
            print("Windows: restarting \(name), whose worker started before this build.")
            try environment.run(environment.cli, "vm", "stop", name)
            try await waitUntilStopped()
            try await startsAlone(name, windowOptions + ["--wait", "agent"])
        }
    }

    func waitUntilStopped() async throws {
        let stopped = try await environment.eventually(timeout: .seconds(120)) {
            try environment.status(of: try spec)?.state.isFinal != false
        }
        guard stopped else { throw CommandFailure(command: "vm stop \(name)", output: "it did not stop in 120 s") }
    }

    // MARK: - Running

    // Every step in the table's order; `selection` nil is the mode's default. An issue names its step, and a thrown
    // error ends the run.
    @discardableResult
    func perform(_ steps: [WindowsStep], selection: [String]?) async throws -> Plan.Report {
        let ledger = try #require(StepLedger.current, "perform needs the test's .namesItsSteps trait")
        let settings = Set(steps.compactMap(\.info.setting).filter { IntegrationEnvironment.setting($0) != nil })
        let planned = Plan.plan(
            steps.map(\.info), mode: mode, selection: selection, settings: settings,
            madeTheMachine: mode != .machine || madeHere, base: origin)
        var report = Plan.Report(
            mode: mode, machine: name, base: base?.name, iso: inputs?.iso, tree: WindowsLibrary.tree(),
            prepare: Plan.Report.Preparation(cloneSeconds: cloneSeconds))
        print(
            Plan.Report.header(
                mode: mode, machine: name, iso: inputs?.iso, base: origin, cloneSeconds: cloneSeconds,
                running: planned.count(where: { $0.decision == .run }), of: planned.count, isoChecked: inputs != nil))
        report.steps = await Plan.results(
            of: planned,
            running: { index in
                let step = planned[index].step
                let started = ContinuousClock.now
                notes = []
                ledger.begin(step.id)
                self.step = step
                defer { self.step = nil }
                var threw = false
                do {
                    try await establish(step.needs, for: step.id)
                    try await steps[index].run(self)
                    try await leavesOneGuest(after: step.id)
                } catch let unmet as UnmetNeed {
                    notes.append(unmet.description)
                    Issue.record(Comment(rawValue: unmet.description))
                } catch is ExpectationFailedError {
                    // #require has recorded its issue.
                    threw = true
                } catch {
                    Issue.record(error)
                    threw = true
                }
                return Plan.Outcome(
                    issues: ledger.end(), threw: threw, notes: notes, seconds: (ContinuousClock.now - started).seconds)
            },
            reporting: { result, index in print(Plan.Report.line(for: result, at: index + 1, of: planned.count)) })
        report.hardware = hardware
        if let disk = try? bundle.rootDisk, FileManager.default.fileExists(atPath: disk.path) {
            report.allocatedBytes = WindowsLibrary.allocatedBytes(of: [disk])
            report.unsharedBytes = isFresh ? nil : WindowsLibrary.unsharedBytes(of: disk)
        }
        print(report.summary)
        if let data = try? report.encoded() {
            Attachment.record(data, named: "windows-run-\(name).json")
        }
        return report
    }

    // MARK: - Needs

    func establish(_ needs: [Plan.Need], for step: String) async throws {
        for need in needs {
            switch need {
            case .firstStart:
                let stopped = try environment.status(of: try spec)?.state.isFinal != false
                guard madeHere, stopped, try isUnstarted else {
                    throw UnmetNeed(
                        description: "\(step) needs a machine this run made and nobody started; \(name) "
                            + (madeHere ? "has started since" : "was made before this run"))
                }
            case .agent:
                try await answers()
            case .desktop:
                try await answers()
                try await showsTheDesktop()
            case .bitLocker:
                try await answers()
                let protection = try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "[string](Get-BitLockerVolume -MountPoint C:).ProtectionStatus")
                guard protection == "On" else {
                    throw UnmetNeed(
                        description: "\(step) needs BitLocker on, which is \(protection): run bitlocker first")
                }
            case .fragmentedDisk:
                try await fragmentsTheDisk(unlessAbove: Plan.fragmentedExtents)
            }
        }
        if !hardwareChecked, !Set(needs).isDisjoint(with: [.agent, .desktop, .bitLocker, .fragmentedDisk]) {
            hardwareChecked = true
            try await checksTheHardware()
        }
    }

    // A first start restarts Windows once, which ends the agent's first connection, and then signs in by itself, so
    // the runner waits for that desktop as first-desktop does.
    func answers() async throws {
        let state = try environment.status(of: try spec)?.state
        if state == .stopping {
            try await waitUntilStopped()
        }
        if state == nil || state == .stopping || state?.isFinal == true {
            let first = try isUnstarted
            try await start()
            if first {
                try await showsTheDesktop(within: .seconds(600))
            }
        } else if state == .paused {
            try environment.run(environment.cli, "vm", "resume", name)
        }
        guard
            try await environment.eventually(
                timeout: .seconds(300),
                {
                    try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                })
        else { throw CommandFailure(command: "vm exec \(name) ver", output: "the guest agent did not answer in 300 s") }
        try await turnsAutomaticUpdatesOff()
    }

    // A clone the run made that cannot start says which base it is a clone of.
    func start() async throws {
        do {
            try await startsAlone(name, windowOptions)
        } catch let failure as CommandFailure where madeHere && base != nil {
            throw CommandFailure(
                command: failure.command, output: "cannot start a clone of \(base?.name ?? ""): \(failure.output)")
        }
        try await turnsAutomaticUpdatesOff()
    }

    // Reject unexpected guests so concurrent VMs cannot distort timing (ADR-0055 point 11).
    func keepsOneGuest(starting: String?) async throws {
        let (running, listed) = try await machinesInTheWay(of: starting, during: step)
        let label = starting ?? "a throwaway clone of \(name)"
        guard running.isEmpty else { throw SecondGuest(starting: label, running: running) }
        if let step, let reason = step.secondGuest, starting != name,
            listed.contains(where: { $0.name == name && !$0.state.isFinal })
        {
            print("Windows: \(step.id) starts \(label) beside \(name): \(reason).")
        }
    }

    func startsAlone(_ starting: String, _ options: String...) async throws {
        try await startsAlone(starting, options)
    }

    func startsAlone(_ starting: String, _ options: [String]) async throws {
        try await keepsOneGuest(starting: starting)
        try IntegrationEnvironment.run(environment.cli, ["vm", "start", starting] + options)
    }

    var windowOptions: [String] { windowless ? ["--no-window"] : [] }

    func leavesOneGuest(after finished: String) async throws {
        let (running, _) = try await machinesInTheWay(of: name, during: nil)
        guard running.isEmpty else { throw LeftAGuest(step: finished, running: running) }
    }

    private func machinesInTheWay(
        of starting: String?, during current: Plan.Step?
    ) async throws -> (running: [String], listed: [VirtualMachineStatus]) {
        var listed: [VirtualMachineStatus] = []
        var running: [String] = []
        _ = try await environment.eventually(timeout: .seconds(30)) {
            listed = try environment.virtualMachines()
            running = Plan.machinesInTheWay(of: starting, run: name, among: listed, step: current)
            return running.isEmpty
        }
        return (running, listed)
    }

    // A clone's first start catches up on days of updates, which hold timed shutdowns past the grace (ADR-0049).
    static let noAutomaticUpdates = [
        "reg.exe", "add", "HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows\\WindowsUpdate\\AU", "/v", "NoAutoUpdate", "/t",
        "REG_DWORD", "/d", "1", "/f",
    ]

    // Once a run, as soon as the agent answers.
    func turnsAutomaticUpdatesOff() async throws {
        guard !automaticUpdatesOff else { return }
        automaticUpdatesOff = try await environment.eventually(timeout: .seconds(300)) {
            _ = try environment.guestOutput(name, Self.noAutomaticUpdates)
            return true
        }
    }

    // The user's desktop is on the screen: signed in at the login or the locked screen, the shell up and the screen
    // awake, which the power plan turns off after 5 minutes without input. A pointer move wakes it: Shift five times
    // in a row asks for Sticky Keys.
    func showsTheDesktop(within limit: Duration = .seconds(300)) async throws {
        let deadline = SuspendingClock.now + limit
        var signedIn = false
        var woken = SuspendingClock.now
        var moves = 0
        while SuspendingClock.now < deadline {
            let screen = (try? environment.run(environment.cli, "vm", "info", name)) ?? ""
            if !signedIn, screen.contains("Screen: the login screen shows") || screen.contains("screen is locked") {
                try signsIn()
                signedIn = true
            } else if screen.contains(" is signed in") {
                if (try? environment.screenText(of: name).isEmpty) == false, hasTheShell() { return }
                if SuspendingClock.now - woken > .seconds(20) {
                    _ = try? environment.run(environment.cli, "vm", "move", name, moves % 2 == 0 ? "200" : "210", "200")
                    moves += 1
                    woken = SuspendingClock.now
                }
            }
            try await Task.sleep(for: .seconds(2), clock: .suspending)
        }
        let screen = (try? environment.screenText(of: name)) ?? ""
        throw CommandFailure(
            command: "vm text \(name)", output: "the desktop did not show in \(Int(limit.seconds)) s: \(screen)")
    }

    private func hasTheShell() -> Bool {
        (try? environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
            "@(Get-Process explorer -ErrorAction SilentlyContinue | ? SessionId -eq (Get-Process -Id $PID).SessionId)"
                + ".Count"))
            .flatMap { Int($0) }.map { $0 > 0 } ?? false
    }

    // One sign-in not verified fails the step or the soak's cycle (ADR-0145).
    private func signsIn() throws {
        let answer = try environment.run(environment.cli, "vm", "sign-in", name)
        guard answer.hasPrefix("Verified") else { throw CommandFailure(command: "vm sign-in \(name)", output: answer) }
    }

    // MARK: - The disk (ADR-0053)

    func stops() async throws {
        let state = try environment.status(of: try spec)?.state
        guard let state, !state.isFinal else { return }
        if state != .stopping {
            try environment.run(environment.cli, "vm", "stop", name)
        }
        try await waitUntilStopped()
    }

    // Fragmentation with the machine stopped: each of 2 rounds clones disk.img and rewrites 200,000 random 4 KiB
    // blocks of its data with their own bytes, which moves them. With `threshold`, a disk in more extents is left as it
    // is. Leaves the machine running and its agent answering; returns the disk's extents.
    @discardableResult
    func fragmentsTheDisk(unlessAbove threshold: Int? = nil) async throws -> Int {
        let disk = try bundle.rootDisk
        if let threshold {
            let extents = try await IntegrationEnvironment.extents(of: disk)
            guard extents <= threshold else { return extents }
            note("the disk was in \(extents) extents and was fragmented first")
        }
        // Fragmenting changes disk.img, after which the runner no longer waits for a first start's desktop.
        if try isUnstarted {
            try await answers()
        }
        try await stops()
        let started = ContinuousClock.now
        try IntegrationEnvironment.fragment(disk, rounds: 2, writes: 200_000)
        let extents = try await IntegrationEnvironment.extents(of: disk)
        print(
            "Disk writes: \(name)'s disk is in \(extents) extents after "
                + "\(IntegrationBase.duration((ContinuousClock.now - started).seconds)) of fragmenting.")
        try await answers()
        return extents
    }

    // Only a base run depends on the list, so only a base run stops when it does not settle.
    func checksTheHardware() async throws {
        let seen: [String]
        do {
            seen = try await WindowsLibrary.devices(of: name, in: environment)
        } catch let failure as CommandFailure where mode != .base {
            hardware = "not compared: \(failure.output)"
            print("Windows hardware: \(hardware ?? "").")
            return
        }
        var compared = base
        if mode == .iso {
            let library = try WindowsLibrary.read(environment)
            compared = library.bases.first { $0.readableManifest?.inputs == inputs && $0.name != name }
        }
        guard let base = compared, let manifest = mode == .iso ? base.readableManifest : origin else {
            hardware = "\(seen.count) devices; no base has this run's inputs"
            print("Windows hardware: \(hardware ?? "").")
            return
        }
        let difference = WindowsBaseManifest.deviceDifference(manifest.devices, seen)
        guard !difference.isEmpty else {
            hardware = "the same \(seen.count) devices as \(base.name)"
            print("Windows hardware: \(hardware ?? "").")
            return
        }
        hardware = "other devices than \(base.name): \(difference.joined(separator: ", "))"
        let lines = difference.joined(separator: "\n")
        switch mode {
        case .machine:
            print("Windows hardware: \(name) lists other devices than \(base.name):\n\(lines)")
        case .iso:
            try WindowsLibrary.mark(base, difference)
            print(
                "Windows hardware: this tree's machine lists other devices than \(base.name), now marked stale:\n\(lines)"
            )
        case .base:
            try WindowsLibrary.mark(base, difference)
            throw CommandFailure(
                command: "Get-PnpDevice",
                output: "\(base.name) lists other devices than this tree's machine; it is marked stale: run make "
                    + "windows-base.\n\(lines)")
        }
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
