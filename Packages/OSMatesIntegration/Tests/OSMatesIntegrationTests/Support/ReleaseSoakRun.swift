import CoreGraphics
import Darwin
import Foundation
import ImageIO
import OSMatesClients
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

// One release soak, used from the test's task alone (ADR-0118): a throwaway clone of the Windows base, the phases of
// ReleaseSoakPlan and their checks, and the checkpoint that lets the next `make soak` of the same commit in the same
// boot of the Mac go on.
final class ReleaseSoakRun {
    typealias Plan = ReleaseSoakPlan

    struct Settings {
        var isEnabled: Bool
        var only: String?
        var folder: URL
        var iso: URL?
        var base: String
        var update: URL?
        var build: Plan.Build
        var offlineFile: URL?

        static var current: Settings {
            Settings(
                isEnabled: IntegrationEnvironment.setting("OSMATES_SOAK") == "1",
                only: IntegrationEnvironment.setting("OSMATES_SOAK_ONLY"),
                folder: IntegrationEnvironment.setting("OSMATES_SOAK_FOLDER").map { URL(filePath: $0) }
                    ?? IntegrationEnvironment.repository.appending(path: ".build/soak"),
                iso: IntegrationEnvironment.setting("OSMATES_WINDOWS_ISO").map { URL(filePath: $0) },
                base: IntegrationEnvironment.setting("OSMATES_WINDOWS_BASE") ?? "auto",
                update: IntegrationEnvironment.setting("OSMATES_WINDOWS_UPDATE").map { URL(filePath: $0) },
                build: IntegrationEnvironment.setting("OSMATES_SOAK_BUILD") == "installed" ? .installed : .release,
                offlineFile: IntegrationEnvironment.setting("OSMATES_SOAK_OFFLINE_FILE").map {
                    URL(filePath: ($0 as NSString).expandingTildeInPath, relativeTo: .currentDirectory())
                        .absoluteURL.standardizedFileURL
                })
        }
    }

    // The Mac's room ran out: the run stops as the host's, not as a failure.
    struct Interrupted: Error, CustomStringConvertible {
        var description: String
    }

    // A boot whose agent did not answer after a forced stop and start, or a machine OSMates turned off, ends the run.
    struct Ended: Error, CustomStringConvertible {
        var check: Plan.Check
        var description: String
    }

    static let work = "C:\\osmates-soak"
    static let checkpointName = "checkpoint.json"

    let environment: IntegrationEnvironment
    let settings: Settings
    let folder: URL
    let windows: WindowsRun
    private(set) var checkpoint: Plan.Checkpoint
    // What checkpoint.json holds, nil before the first write of a new run.
    private var saved: Plan.Checkpoint?
    private var start: (phase: Int, cycle: Int, redo: Bool, update: Plan.UpdateStep?)
    private var current: Plan.Cycle
    private var cycleClocks = (suspending: SuspendingClock.now, continuous: ContinuousClock.now)

    var name: String { windows.name }
    var selection: [Plan.Phase] { checkpoint.report.selection }

    private init(
        environment: IntegrationEnvironment, settings: Settings, folder: URL, windows: WindowsRun,
        checkpoint: Plan.Checkpoint, saved: Plan.Checkpoint?,
        start: (phase: Int, cycle: Int, redo: Bool, update: Plan.UpdateStep?)
    ) {
        self.environment = environment
        self.settings = settings
        self.folder = folder
        self.windows = windows
        self.checkpoint = checkpoint
        self.saved = saved
        self.start = start
        current = Plan.Cycle(phase: "", index: 0, kind: .end, started: .now)
    }

    // MARK: - Preparing

    // The preflight, then the unfinished run of this request and boot of the Mac, or a new one; any other unfinished run
    // is abandoned first.
    static func prepare(in environment: IntegrationEnvironment) async throws -> ReleaseSoakRun {
        let settings = Settings.current
        let selection = try Plan.select(settings.only)
        let iso = try #require(settings.iso, "make soak sets OSMATES_WINDOWS_ISO")
        let tree = try Tree.read(soaking: environment.app)
        let hostSession = try #require(HostReads.string("kern.bootsessionuuid"), "kern.bootsessionuuid")
        let inputs = try await WindowsLibrary.inputs(iso: iso)
        let offline = try activation(of: settings.offlineFile, environment)
        let asked = Plan.Request(
            commit: tree.commit, clean: tree.clean, selection: selection, build: settings.build,
            app: environment.app.path, iso: inputs.iso, activation: offline)
        try FileManager.default.createDirectory(at: settings.folder, withIntermediateDirectories: true)
        var abandoned: [Plan.Abandoned] = []
        if let latest = latestCheckpoint(in: settings.folder) {
            let (folder, checkpoint) = latest
            let kept: Plan.Clone =
                try checkpoint.finished ? .kept : Self.clone(checkpoint.report.machine, in: environment)
            switch Plan.resumption(
                of: checkpoint, asked: asked, hostSession: hostSession, clone: kept,
                panics: HostReads.panics(since: checkpoint.written))
            {
            case .continue(let phase, let cycle, let redo, let update):
                try preflight(
                    environment, settings, selection: checkpoint.report.selection, own: checkpoint.report.machine)
                if let activation = asked.activation {
                    try checksTheActivation(activation, environment)
                }
                return try await resume(
                    Plan.resumed(checkpoint, asked: asked), in: folder, environment: environment, settings: settings,
                    iso: iso, inputs: inputs, start: (phase, cycle, redo, update))
            case .abandon(let reason):
                abandoned.append(abandon(checkpoint, in: folder, reason, environment: environment))
            case .finished:
                break
            }
        }
        try preflight(environment, settings, selection: selection, own: nil)
        return try await begin(
            environment: environment, settings: settings, iso: iso, inputs: inputs, asked: asked, tree: tree,
            hostSession: hostSession, abandoned: abandoned)
    }

    static func activation(of file: URL?, _ environment: IntegrationEnvironment) throws -> Plan.Activation? {
        switch try account(environment).account.availability {
        case .notInThisBuild:
            if file != nil {
                print("Release soak: \(environment.app.path) has no account, so it imports no activation file.")
            }
            return nil
        case .signedIn:
            throw UnmetNeed(
                description: "the release soak needs this Mac signed out of its account, as a signed-in osmatesd "
                    + "rotates its refresh token in the login keychain: run osmates account sign-out first")
        case .signedOut:
            break
        }
        guard let file else { return nil }
        guard FileManager.default.isReadableFile(atPath: file.path) else {
            throw UnmetNeed(description: "the release soak needs the activation file \(file.path), which it can't read")
        }
        return Plan.Activation(path: file.path, sha256: try WindowsLibrary.sha256(of: file))
    }

    static func account(_ environment: IntegrationEnvironment) throws -> AccountOverview {
        try PublishedJSON.decoder().decode(
            AccountOverview.self, from: Data(environment.run(environment.cli, "account", "show", "--json").utf8))
    }

    // The app's own command line, before anything starts the clone; the file goes into osmatesd's account folder.
    static func importsTheActivation(_ activation: Plan.Activation, _ environment: IntegrationEnvironment) throws {
        let imported = try IntegrationEnvironment.finished(
            environment.cli, ["account", "import", activation.path, "--json"])
        guard imported.worked else {
            throw UnmetNeed(
                description: "osmates account import \(activation.path) ended with \(imported.status): "
                    + String(imported.errors.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)))
        }
        try checksTheActivation(activation, environment)
        print("Release soak: imported the activation file \(activation.path), SHA-256 \(activation.sha256).")
    }

    static func checksTheActivation(_ activation: Plan.Activation, _ environment: IntegrationEnvironment) throws {
        let shown = try account(environment)
        if let problem = Plan.judgeActivation(shown.account, shown.entitlement, at: .now) {
            throw UnmetNeed(description: "osmates account show says no Pro from \(activation.path): \(problem)")
        }
    }

    static func clone(_ name: String, in environment: IntegrationEnvironment) throws -> Plan.Clone {
        let library = try WindowsLibrary.read(environment)
        guard let listed = library.listing.machines.first(where: { $0.status.name == name }) else { return .gone }
        guard let origin = listed.configuration?.origin, library.base(withID: origin.machine)?.readableManifest != nil
        else {
            return .baseGone(listed.configuration?.origin?.name ?? "unknown")
        }
        return .kept
    }

    static func preflight(
        _ environment: IntegrationEnvironment, _ settings: Settings, selection: [Plan.Phase], own: String?
    ) throws {
        var unmet = try hostNeeds(
            environment, memory: Plan.minimumMemory, free: Plan.minimumFreeBytes,
            beside: "beside the base, the ISO and the update", own: own)
        if selection.contains(where: { $0.kind == .cumulativeUpdate }) {
            let folder = settings.update
            let packages = folder.flatMap {
                try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
            }?.filter { $0.pathExtension == "msu" }
            if folder == nil || packages?.isEmpty != false
                || !FileManager.default.fileExists(atPath: folder?.appending(path: "build.txt").path ?? "")
            {
                unmet.append(
                    "the pinned cumulative update in OSMATES_WINDOWS_UPDATE, which make soak fetches with "
                        + "scripts/test/fetch-test-tools.sh")
            }
        }
        guard unmet.isEmpty else {
            throw UnmetNeed(description: "the release soak needs " + unmet.joined(separator: "; "))
        }
    }

    // No machine running but its own, for one guest at a time (ADR-0118, ADR-0211).
    static func hostNeeds(
        _ environment: IntegrationEnvironment, memory minimum: UInt64, free bound: Int64, beside: String, own: String?
    ) throws -> [String] {
        var unmet: [String] = []
        if HostReads.string("hw.machine") != "arm64" {
            unmet.append("an Apple silicon Mac; this is \(HostReads.string("hw.machine") ?? "unknown")")
        }
        let memory = ProcessInfo.processInfo.physicalMemory
        if memory < minimum {
            unmet.append("\(minimum >> 30) GiB of memory or more; this Mac has \(memory >> 30) GiB")
        }
        if let free = HostReads.freeBytes(), free < bound {
            unmet.append(
                "\(bound / 1_000_000_000) GB free on the library's volume \(beside); it has \(free / 1_000_000_000) GB: "
                    + "free some space first")
        }
        let others = try environment.runningMachines().map(\.name).filter { $0 != own }
        if !others.isEmpty {
            unmet.append("no other machine running, for one guest at a time; stop \(others.joined(separator: ", "))")
        }
        return unmet
    }

    static func latestCheckpoint(in folder: URL) -> (URL, Plan.Checkpoint)? {
        latest(Plan.Checkpoint.self, in: folder)
    }

    static func latest<Checkpoint: SoakCheckpoint>(_ type: Checkpoint.Type, in folder: URL) -> (URL, Checkpoint)? {
        let runs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return runs.compactMap { run -> (URL, Checkpoint)? in
            guard let data = try? Data(contentsOf: run.appending(path: checkpointName)),
                let checkpoint = try? Plan.decoder.decode(Checkpoint.self, from: data)
            else { return nil }
            return (run, checkpoint)
        }.max { $0.1.written < $1.1.written }
    }

    static func abandon(
        _ checkpoint: Plan.Checkpoint, in folder: URL, _ reason: Plan.Abandon, environment: IntegrationEnvironment
    ) -> Plan.Abandoned {
        abandon(checkpoint, of: "Release soak", in: folder, reason, environment: environment) { report, folder in
            try report.encoded().write(to: folder.appending(path: "report.json"), options: .atomic)
            try report.junit.xml().write(to: folder.appending(path: "junit.xml"), options: .atomic)
        }
    }

    // Its report gets the host's finding, its clone goes, and it is never resumed.
    static func abandon<Checkpoint: SoakCheckpoint>(
        _ checkpoint: Checkpoint, of soak: String, in folder: URL, _ reason: Plan.Abandon,
        environment: IntegrationEnvironment, writes: (Checkpoint.Report, URL) throws -> Void
    ) -> Plan.Abandoned {
        var checkpoint = checkpoint
        let finding = Plan.Finding(.host, "abandoned: \(reason)")
        checkpoint.report.findings.append(finding)
        checkpoint.report.wasAbandoned = true
        checkpoint.report.conclude(at: .now)
        checkpoint.finished = true
        checkpoint.written = .now
        try? checkpoint.encoded().write(to: folder.appending(path: checkpointName), options: .atomic)
        try? writes(checkpoint.report, folder)
        environment.delete(checkpoint.report.machine)
        print("\(soak): abandoned run \(checkpoint.report.run): \(reason); deleted \(checkpoint.report.machine).")
        return Plan.Abandoned(run: checkpoint.report.run, findings: [finding])
    }

    static func begin(
        environment: IntegrationEnvironment, settings: Settings, iso: URL, inputs: WindowsBaseManifest.Inputs,
        asked: Plan.Request, tree: Tree, hostSession: String, abandoned: [Plan.Abandoned]
    ) async throws -> ReleaseSoakRun {
        let id = UUID().uuidString.prefix(6).lowercased()
        let folder = settings.folder.appending(path: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let windows = WindowsRun(environment: environment, mode: .base, iso: iso, inputs: inputs, name: "it-soak-\(id)")
        windows.windowless = true
        var started: ReleaseSoakRun?
        for step in Plan.opening(asked) {
            switch step {
            case .importsTheActivation(let activation):
                try importsTheActivation(activation, environment)
            case .clonesTheBase:
                try windows.cloneTheBase(settings.base)
            case .startsTheClone:
                var report = Plan.Report(
                    run: id, version: tree.version, commit: tree.commit, clean: tree.clean, build: settings.build,
                    app: environment.app.path, folder: folder.path, host: HostReads.host(), machine: windows.name,
                    base: windows.base?.name ?? settings.base, iso: inputs.iso, selection: asked.selection,
                    started: .now)
                report.abandoned = abandoned
                report.activation = asked.activation
                let run = ReleaseSoakRun(
                    environment: environment, settings: settings, folder: folder, windows: windows,
                    checkpoint: Plan.Checkpoint(report: report, hostSession: hostSession), saved: nil,
                    start: (0, 1, false, nil))
                let phases = asked.selection.map { "\($0.id) \($0.count)" }.joined(separator: ", ")
                print(
                    "Release soak \(id): \(windows.name), a clone of \(report.base), \(phases); OSMates \(tree.version) "
                        + "at \(tree.commit.prefix(8))\(tree.clean ? "" : " with changes"), "
                        + "\(settings.build.rawValue) build\(asked.activation.map { ", Pro from \($0.path)" } ?? ""); "
                        + "folder \(folder.path).")
                do {
                    try await run.prepareTheClone()
                } catch {
                    // No checkpoint names the clone yet, so no later run would take it.
                    environment.remove(windows.name)
                    throw error
                }
                started = run
            }
        }
        return try #require(started, "a new run's opening starts its clone")
    }

    static func resume(
        _ checkpoint: Plan.Checkpoint, in folder: URL, environment: IntegrationEnvironment, settings: Settings,
        iso: URL, inputs: WindowsBaseManifest.Inputs,
        start: (phase: Int, cycle: Int, redo: Bool, update: Plan.UpdateStep?)
    ) async throws -> ReleaseSoakRun {
        let windows = WindowsRun(
            environment: environment, mode: .machine, iso: iso, inputs: inputs, name: checkpoint.report.machine)
        windows.windowless = true
        try await windows.takeTheMachine(cloning: nil)
        let run = ReleaseSoakRun(
            environment: environment, settings: settings, folder: folder, windows: windows, checkpoint: checkpoint,
            saved: checkpoint, start: start)
        print(
            "Release soak \(checkpoint.report.run): resuming on \(windows.name) at "
                + "\(run.selection.indices.contains(start.phase) ? run.selection[start.phase].id : "the end") "
                + "#\(start.cycle)\(start.redo ? ", which the last run cut" : "")"
                + "\(checkpoint.report.clean ? "" : "; the tree has had changes in its code, so it makes no record").")
        // A machine the cut left stopped starts again, which counts as no cycle. An update in flight keeps the agent
        // away for longer than any start waits, so its own wait follows.
        let state = try environment.status(of: try windows.spec)?.state
        if start.update != nil {
            if state == nil || state?.isFinal == true {
                try await windows.startsAlone(windows.name, windows.windowOptions)
            }
        } else {
            if state == nil || state?.isFinal == true {
                try await windows.startsAlone(windows.name, windows.windowOptions + ["--wait", "agent"])
            }
            try await windows.answers()
        }
        run.checkpoint.daemon = try environment.daemonProcessIdentifier()
        return run
    }

    // 6 GiB before the first start and the disk the plan names; keep-awake once the agent answers; then the first
    // probe, which only takes the event ids, and what the end compares with.
    func prepareTheClone() async throws {
        try await Self.setsUp(windows)
        checkpoint.devices = try await WindowsLibrary.devices(of: name, in: environment)
        checkpoint.daemon = try environment.daemonProcessIdentifier()
        checkpoint.auditProblems = try auditProblems()
        checkpoint.report.windowsBefore = try WindowsServicing.build(of: name, in: environment)
        if let folder = settings.update, selection.contains(where: { $0.kind == .cumulativeUpdate }) {
            let pin = try String(contentsOf: folder.appending(path: "build.txt"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let before = checkpoint.report.windowsBefore ?? ""
            guard WindowsServicing.isOlder(before, than: pin) else {
                throw UnmetNeed(
                    description: "Windows is at \(before), not older than the update's pin \(pin): update the pin in "
                        + "scripts/test/fetch-test-tools.sh (ADR-0060)")
            }
        }
        current = Plan.Cycle(phase: "prepare", index: 0, kind: .end, started: .now)
        try await probes(kind: .restarts)
        if !current.findings.isEmpty {
            checkpoint.report.findings += current.findings.map {
                Plan.Finding($0.check, "before the first cycle: \($0.detail)")
            }
        }
        try write()
    }

    static func setsUp(_ windows: WindowsRun) async throws {
        let (environment, name) = (windows.environment, windows.name)
        try environment.run(environment.cli, "vm", "set", name, "--memory", "\(Plan.guestMemory >> 30)G")
        if try windows.configuration().diskSize < Plan.diskSize {
            try environment.run(environment.cli, "vm", "set", name, "--disk", "\(Plan.diskSize >> 30)G")
        }
        try await windows.answers()
        try environment.run(environment.cli, "vm", "set", name, "--keep-awake")
        try await windows.checksTheHardware()
    }

    // MARK: - Running

    // Every selected cycle from where the run stands. A failed check is recorded and the soak goes on; only an
    // interruption of the host, a machine that does not come back or a step of the soak itself ends it early. The
    // test's time limit cancels the task, which leaves the checkpoint unfinished for the next `make soak`.
    func soak() async throws {
        var (phase, cycle, redo, update) = start
        do {
            while phase < selection.count {
                while cycle <= selection[phase].count {
                    try await perform(phase: phase, cycle: cycle, resumed: redo, update: update)
                    (redo, update) = (false, nil)
                    cycle += 1
                }
                (phase, cycle) = (phase + 1, 1)
            }
        } catch let interrupted as Interrupted {
            checkpoint.report.interrupted = interrupted.description
            print("Release soak: interrupted: \(interrupted).")
        } catch let error where Self.isCancellation(error) {
            print(
                "Release soak \(checkpoint.report.run): cut at \(selection[min(phase, selection.count - 1)].id) "
                    + "#\(cycle); the next make soak of this commit goes on with \(name).")
            throw error
        } catch {
            let finding =
                (error as? Ended).map { Plan.Finding($0.check, $0.description) }
                ?? Plan.Finding(.host, "the soak's step failed: \(error)")
            checkpoint.report.findings.append(finding)
            checkpoint.report.notRun = notRun(after: (phase, cycle))
            print("Release soak: ended at \(selection[min(phase, selection.count - 1)].id) #\(cycle): \(finding).")
        }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || Task.isCancelled
    }

    func notRun(after position: (phase: Int, cycle: Int)) -> Int {
        selection.enumerated().reduce(0) { sum, item in
            if item.offset < position.phase { return sum }
            if item.offset == position.phase { return sum + max(0, item.element.count - position.cycle) }
            return sum + item.element.count
        }
    }

    private func perform(phase index: Int, cycle: Int, resumed: Bool, update: Plan.UpdateStep?) async throws {
        try checksTheHostsRoom()
        let phase = selection[index]
        current = Plan.Cycle(phase: phase.id, index: cycle, kind: phase.kind, started: .now, resumed: resumed)
        cycleClocks = (SuspendingClock.now, ContinuousClock.now)
        if resumed {
            checkpoint.report.resumes.append(
                Plan.Resume(phase: phase.id, cycle: cycle, cause: .processEnded, at: .now))
        }
        checkpoint.position = Plan.Position(phase: index, cycle: cycle, done: false)
        if !Plan.isUpdate(phase.kind) || update == nil {
            checkpoint.update = nil
        }
        try write()
        var ending: (any Error)?
        do {
            switch phase.kind {
            case .restarts: try await restarts(index: cycle)
            case .coldBoots: try await coldBoots(index: cycle)
            case .featureUpdate: try await updatesTheFeatures(from: update)
            case .cumulativeUpdate: try await installsTheCumulativeUpdate(from: update)
            case .displays: try await checksTheDisplaySizes()
            case .end: try await endChecks()
            }
        } catch let error where !Self.isCancellation(error) {
            ending = error
        }
        try Task.checkCancellation()
        let (awake, slept) = Plan.slept(
            continuous: ContinuousClock.now - cycleClocks.continuous,
            suspending: SuspendingClock.now - cycleClocks.suspending)
        current.awake = awake
        current.slept = slept
        HostReads.sample(into: &current)
        if Plan.restartsTheDaemon(phase: phase.id, cycle: cycle, done: checkpoint.daemonRestarts), ending == nil {
            try await restartsTheDaemon(phase: phase.id)
        }
        if !current.findings.isEmpty {
            keepsWhatFailed()
        }
        checkpoint.report.cycles.append(current)
        checkpoint.position.done = true
        try write()
        print(line(for: current))
        if let ending { throw ending }
        if let free = current.free, free < Plan.interruptBelowBytes {
            throw Interrupted(description: "the library's volume has \(free / 1_000_000_000) GB free")
        }
    }

    func line(for cycle: Plan.Cycle) -> String {
        let times = [("boot manager", cycle.bootManager), ("agent", cycle.agent), ("login", cycle.loginScreen)]
            .compactMap { label, value in value.map { "\(label) \(Int($0)) s" } }.joined(separator: ", ")
        let outcome =
            cycle.findings.isEmpty ? "passed" : "failed: \(cycle.findings.map(\.description).joined(separator: "; "))"
        return "Release soak \(cycle.phase) #\(cycle.index)\(cycle.resumed ? " (resumed)" : ""): \(outcome)"
            + (times.isEmpty ? "" : "; \(times)") + (cycle.slept > 0 ? "; the Mac slept \(Int(cycle.slept)) s" : "")
    }

    func fail(_ check: Plan.Check, _ detail: String) {
        current.findings.append(Plan.Finding(check, detail))
    }

    func note(_ text: String) {
        current.notes.append(text)
    }

    func write() throws {
        checkpoint.written = .now
        try save(checkpoint)
    }

    private func save(_ written: Plan.Checkpoint) throws {
        try written.encoded().write(to: folder.appending(path: Self.checkpointName), options: .atomic)
        saved = written
    }

    func seconds(since instant: SuspendingClock.Instant) -> Double {
        (SuspendingClock.now - instant).seconds
    }

    // MARK: - Boots

    func restarts(index: Int) async throws {
        let id = try windows.configuration().id
        let spec = try windows.spec
        if Plan.signsIn(kind: .restarts, index: index) {
            await signsIn()
        }
        let worker = environment.workers(of: id).first
        let mark = try environment.lastEvent(of: name)
        let before = Plan.bootManagerLines(in: environment.console(of: spec))
        let asked = SuspendingClock.now
        _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
        try await boots(kind: .restarts, asked: asked, consoleBefore: before, spec: spec)
        if let finding = Plan.judgeWorker(kind: .restarts, before: worker, after: environment.workers(of: id).first) {
            current.findings.append(finding)
        }
        try await afterTheBoot(kind: .restarts, mark: mark)
    }

    func coldBoots(index: Int) async throws {
        let id = try windows.configuration().id
        let spec = try windows.spec
        if Plan.signsIn(kind: .coldBoots, index: index) {
            await signsIn()
        }
        let worker = environment.workers(of: id).first
        let mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "stop", name)
        var stopped = try await environment.eventually(timeout: Plan.Bounds.stop) {
            try environment.status(of: spec)?.state == .stopped
        }
        if !stopped, try environment.status(of: spec)?.shutdownWait != nil {
            note("Windows worked on its shutdown, and the stop waited for it (ADR-0060)")
            stopped = try await environment.eventually(timeout: Plan.Bounds.servicingStop, every: .seconds(5)) {
                try environment.status(of: spec)?.state == .stopped
            }
        } else if !stopped {
            let state = try environment.status(of: spec)?.state.rawValue ?? "gone"
            fail(.stop, "Windows did not stop within 28 s: \(state)")
            stopped = try await environment.eventually(timeout: IntegrationEnvironment.powerOffBound) {
                try environment.status(of: spec)?.state == .stopped
            }
        }
        if !stopped {
            try await forcesTheStop()
        }
        if !(try await environment.eventually(timeout: Plan.Bounds.workerExit) { environment.workers(of: id).isEmpty })
        {
            fail(.worker, "worker \(environment.workers(of: id)) still ran 30 s after the stop")
        }
        let asked = SuspendingClock.now
        do {
            try await windows.startsAlone(name, windows.windowOptions + ["--wait", "agent"])
        } catch {
            fail(.agent, "the start did not reach the agent: \(error)")
            try await recovers()
        }
        current.agent = seconds(since: asked)
        if let agent = current.agent, agent > Plan.Bounds.agent.seconds {
            fail(.agent, "the agent answered \(Int(agent)) s after the start")
        }
        var lines = 0
        let started = try await environment.eventually(timeout: Plan.Bounds.bootManager) {
            lines = Plan.bootManagerLines(in: environment.console(of: spec))
            return Plan.bootManagerStarted(kind: .coldBoots, before: 0, after: lines)
        }
        if !started {
            fail(.bootManager, "the new worker's console has no Windows Boot Manager line")
        }
        try await showsTheLoginScreen(since: asked)
        if let finding = Plan.judgeWorker(kind: .coldBoots, before: worker, after: environment.workers(of: id).first) {
            current.findings.append(finding)
        }
        try await afterTheBoot(kind: .coldBoots, mark: mark)
    }

    func boots(kind: Plan.Kind, asked: SuspendingClock.Instant, consoleBefore: Int, spec: VirtualMachineSpec)
        async throws
    {
        var lines = consoleBefore
        let started = try await environment.eventually(timeout: Plan.Bounds.bootManager) {
            lines = Plan.bootManagerLines(in: environment.console(of: spec))
            return Plan.bootManagerStarted(kind: kind, before: consoleBefore, after: lines)
        }
        if started {
            current.bootManager = seconds(since: asked)
        } else {
            fail(
                .bootManager,
                "Windows Boot Manager did not start within 120 s; the console ends: "
                    + String(environment.console(of: spec).suffix(300)))
        }
        if try await answers(within: Plan.Bounds.agent) {
            current.agent = seconds(since: asked)
        } else {
            fail(.agent, "the guest agent did not answer within 300 s; \(screen())")
            try await recovers()
        }
        try await showsTheLoginScreen(since: asked)
    }

    func answers(within bound: Duration) async throws -> Bool {
        try await environment.eventually(timeout: bound, every: .seconds(2)) {
            (try? environment.guestOutput(name, "cmd.exe", "/c", "ver"))?.contains("Microsoft Windows") == true
        }
    }

    func showsTheLoginScreen(since asked: SuspendingClock.Instant) async throws {
        let shown = try await environment.eventually(timeout: Plan.Bounds.loginScreen, every: .seconds(2)) {
            (try? environment.run(environment.cli, "vm", "info", name))?.contains("Screen: the login screen shows")
                == true
        }
        if shown {
            current.loginScreen = seconds(since: asked)
        } else {
            fail(.loginScreen, "the login screen did not show within 300 s; \(screen())")
        }
    }

    func screen() -> String {
        let text = (try? environment.screenText(of: name)) ?? ""
        if ForcedStartOutcome.showsWindowsRE(text) {
            fail(.recovery, "Windows RE shows: \(text.prefix(200))")
        }
        return "the screen: \(text.isEmpty ? "unread" : String(text.prefix(200)))"
    }

    // A machine that did not come back gets one forced stop and start; without its agent then, the run ends.
    func recovers() async throws {
        let spec = try windows.spec
        if let status = try environment.status(of: spec), status.state == .failed {
            throw Ended(check: .bugcheck, description: "OSMates turned \(name) off: \(status.detail ?? "no detail")")
        }
        try await forcesTheStop()
        do {
            try await windows.startsAlone(name, windows.windowOptions + ["--wait", "agent"])
        } catch {
            throw Ended(check: .agent, description: "the agent did not answer after a forced stop and start: \(error)")
        }
        note("the machine was forced off and started again")
    }

    func forcesTheStop() async throws {
        let spec = try windows.spec
        _ = try? environment.run(environment.cli, "vm", "stop", name, "--force")
        let stopped = try await environment.eventually(timeout: IntegrationEnvironment.powerOffBound) {
            try environment.status(of: spec)?.state.isFinal != false
        }
        guard stopped else {
            throw Ended(check: .stop, description: "\(name) did not stop after a forced stop")
        }
    }

    func signsIn() async {
        do {
            try await windows.showsTheDesktop()
            current.signedIn = true
        } catch {
            fail(.signIn, "\(error)")
        }
    }

    func afterTheBoot(kind: Plan.Kind, mark: UInt64) async throws {
        let restarted = "the guest restarted"
        var events = (try? environment.events(of: name, after: mark)) ?? []
        // On a loaded Mac the event can come after the login screen.
        if kind == .restarts, !events.contains(where: { $0.contains(restarted) }) {
            _ = try await environment.eventually(timeout: Plan.Bounds.restartedEvent, every: .seconds(2)) {
                events = (try? environment.events(of: name, after: mark)) ?? events
                return events.contains { $0.contains(restarted) }
            }
        }
        let restarts = events.count { $0.contains(restarted) }
        checkpoint.restartsCounted += restarts
        if kind == .restarts, restarts == 0 {
            fail(.restarted, "no restarted event within \(Int(Plan.Bounds.restartedEvent.seconds)) s")
        }
        for line in events where line.contains("Windows' screen showed") {
            fail(.bugcheck, line)
        }
        if try environment.status(of: try windows.spec)?.state == .failed {
            throw Ended(check: .bugcheck, description: "OSMates turned \(name) off as a restart loop")
        }
        _ = screen()
        try await probes(kind: kind)
        readsTheMemory()
        checksTheHost()
    }

    // `vm info --json`'s figure of the worker; one it does not give is a note, not a failure (ADR-0149 point 7).
    func readsTheMemory() {
        guard let info = try? environment.info(of: name), let memory = info.memory else {
            return note("vm info gave no memory figure")
        }
        let worker = info.status.workerProcessIdentifier
        if let finding = Plan.judgeMemory(memory, worker: worker, after: checkpoint.report.cycles) {
            current.findings.append(finding)
        }
        current.worker = worker
        current.footprint = memory.footprint
        current.footprintPeak = memory.peak
        checkpoint.report.memoryBudget = checkpoint.report.memoryBudget ?? memory.budget.bytes
    }

    // MARK: - The probe

    static let gateway = "(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Select-Object -First 1).NextHop"

    // The first list of ADR-0118 point 7 as the probe matches it: $hk, any such event, and $hn, one that must name a
    // service or program; $wk, the known errors' witnesses.
    static var hardKeys: String {
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        let any = Plan.probeKeys.filter { $0.naming.isEmpty }.map { quoted($0.key) }.joined(separator: ",")
        let naming = Plan.probeKeys.filter { !$0.naming.isEmpty }.map { key in
            "\(quoted(key.key))=@(\(key.naming.map(quoted).joined(separator: ",")))"
        }.joined(separator: "; ")
        let witnesses = Plan.witnessKeys.map(quoted).joined(separator: ",")
        return "$hk=@(\(any)); $hn=@{\(naming)}; $wk=@(\(witnesses)); "
    }

    // One PowerShell run after every boot; it prints what ReleaseSoakPlan.Probe decodes, in UTF-8, which a hidden
    // console's code page is not. $u is the per-probe server's URL, $ls and $la the last EventRecordIDs of System and
    // Application, -1 on the first probe, which only takes them. TPM-WMI 1041's one property, the pre-attestation
    // check's JSON, becomes the names of the checks that failed. No function name is one of PowerShell's aliases, which
    // come first; the comma keeps a one-item list from unrolling into its item.
    static let probeScript =
        hardKeys + """
            [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); $ProgressPreference='SilentlyContinue'; \
            $w=[Diagnostics.Stopwatch]::StartNew(); $r=[ordered]@{utc=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()}; \
            function Shorten($t,$n){ if ($t -eq $null) { '' } elseif ($t.Length -gt $n) { $t.Substring(0,$n) } else { $t } }; \
            function UnixMs($d){ [DateTimeOffset]::new($d.ToUniversalTime()).ToUnixTimeMilliseconds() }; \
            function IsHard($l,$e){ $s="$($l.ToLower())|$(($e.ProviderName -replace '^Microsoft-Windows-','').ToLower())"; \
            if ($hk -contains $s -or $hk -contains "$s|$($e.Id)") { return $true }; $x=$hn["$s|$($e.Id)"]; \
            if (-not $x) { return $false }; $t=[string]$e.Message+' '+((@($e.Properties) | % { [string]$_.Value }) -join ' '); \
            [bool]@($x | ? { $t.IndexOf($_,[StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count }; \
            $r.boot=UnixMs (Get-CimInstance Win32_OperatingSystem).LastBootUpTime; \
            $v=Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion'; \
            $r.build="$($v.CurrentBuild).$($v.UBR)"; $r.uuid=[string](Get-CimInstance Win32_ComputerSystemProduct).UUID; \
            $p=@(Get-PnpDevice -PresentOnly); \
            $g=$p | ? { $_.InstanceId -like 'PCI\\VEN_1AF4&DEV_1050*' } | Select-Object -First 1; \
            $c=Get-CimInstance Win32_VideoController | ? { $_.PNPDeviceID -like 'PCI\\VEN_1AF4&DEV_1050*' } | \
            Select-Object -First 1; \
            $r.display=@{found=[bool]$g; status=[string]$g.Status; code=[int]$g.ConfigManagerErrorCode; \
            width=[int]$c.CurrentHorizontalResolution; height=[int]$c.CurrentVerticalResolution}; \
            $a=Get-NetAdapter | ? { $_.PnPDeviceID -like 'PCI\\VEN_1AF4&DEV_1041*' } | Select-Object -First 1; \
            $n=@{found=[bool]$a; status=[string]$a.Status; mac=[string]$a.MacAddress; addresses=@(); gateway=''; \
            fetched=[int64]0}; \
            if ($a) { $n.addresses=@(Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 \
            -ErrorAction SilentlyContinue | % { @{address=[string]$_.IPAddress; origin=[string]$_.PrefixOrigin} }); \
            $n.gateway=[string](@(Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' \
            -ErrorAction SilentlyContinue) | Select-Object -First 1).NextHop }; \
            if ($u) { $n.fetched=[int64](& curl.exe -s -o NUL --max-time 120 -w '%{size_download}' $u) }; \
            $r.network=$n; $null=New-Item -ItemType Directory -Force C:\\osmates-soak; \
            $m='C:\\osmates-soak\\marker.bin'; $mn='C:\\osmates-soak\\marker.next'; \
            $h=$null; if (Test-Path $m) { $h=(Get-FileHash $m -Algorithm SHA256).Hash.ToLower() }; \
            $b=[byte[]]::new(\(Plan.markerBytes)); \
            [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b); \
            $f=[IO.FileStream]::new($mn,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,1048576,\
            [IO.FileOptions]::WriteThrough); $f.Write($b,0,$b.Length); $f.Flush($true); $f.Close(); \
            $r.marker=@{found=$h; written=([BitConverter]::ToString(\
            [Security.Cryptography.SHA256]::Create().ComputeHash($b)) -replace '-','').ToLower()}; \
            $r.devices=@($p | ? { [int]$_.ConfigManagerErrorCode -ne 0 } | % { @{id=Shorten ([string]$_.InstanceId) 300; \
            name=Shorten ([string]$_.FriendlyName) 300; code=[int]$_.ConfigManagerErrorCode; present=[bool]$_.Present} }); \
            function LogRange($l,$k){ $o=Get-WinEvent -LogName $l -MaxEvents 1 -Oldest -ErrorAction SilentlyContinue; \
            $e=Get-WinEvent -LogName $l -MaxEvents 1 -ErrorAction SilentlyContinue; \
            $x=@{oldest=[int64]$o.RecordId; newest=[int64]$e.RecordId; from=[int64]$k}; \
            if ($k -ge 0 -and $x.newest -lt $k) { $x.from=[Math]::Max(0,$x.oldest-1) }; $x }; \
            function Key($e){ "system|$(($e.ProviderName -replace '^Microsoft-Windows-','').ToLower())|$($e.Id)" }; \
            function Values($l,$e){ if ($l -eq 'System' -and (Key $e) -eq 'system|tpm-wmi|1041') { $j=$null; \
            try { $j=[string]$e.Properties[0].Value | ConvertFrom-Json } catch {}; if (-not $j) { return ,@('unread') }; \
            return ,@((@($j.Required)+@($j.Expected) | ? { $_.Value -ne $_.DesiredValue } | % { [string]$_.Field }) \
            -join ',') }; ,@($e.Properties | % { [string]$_.Value }) }; \
            $sr=LogRange 'System' $ls; $ar=LogRange 'Application' $la; $i=@(); \
            if ($sr.from -ge 0) { $i+=@(Get-WinEvent -LogName System -FilterXPath "*[System[EventRecordID>$($sr.from)]]" \
            -ErrorAction SilentlyContinue | ? { $_.Level -in 1,2 -or (IsHard 'System' $_) -or $wk -contains (Key $_) } \
            | % { [pscustomobject]@{log='System'; e=$_; v=(Values 'System' $_)} }) }; \
            if ($ar.from -ge 0) { $i+=@(Get-WinEvent -LogName Application -FilterXPath \
            "*[System[EventRecordID>$($ar.from) and (EventID=1000 or EventID=1001 or EventID=1002)]]" \
            -ErrorAction SilentlyContinue | ? { $_.ProviderName -in 'Application Error','Application Hang',\
            'Windows Error Reporting' } | % { [pscustomobject]@{log='Application'; e=$_; v=(Values 'Application' $_)} }) }; \
            $gs=@($i | Group-Object { $_.log+'|'+$_.e.ProviderName+'|'+$_.e.Id+'|'+$_.e.Level+'|'+[string]$_.v[0] } | \
            Sort-Object { $q=$_.Group[0]; if (IsHard $q.log $q.e) { 0 } elseif ($q.log -eq 'System' -and \
            $wk -contains (Key $q.e)) { 1 } else { 1+[int]$q.e.Level } }); \
            $r.events=@{system=$sr; application=$ar; cut=($gs.Count -gt 50); groups=@($gs | Select-Object -First 50 | \
            % { $o=$_.Group[0]; $q=$o.e; @{log=$o.log; provider=[string]$q.ProviderName; id=[int]$q.Id; \
            level=[int]$q.Level; count=$_.Count; message=Shorten ([string]$q.Message) 300; \
            properties=@($o.v | Select-Object -First 4 | % { Shorten $_ 120 })} })}; \
            $r.minidumps=@(Get-ChildItem C:\\Windows\\Minidump -Filter *.dmp -ErrorAction SilentlyContinue | % Name); \
            $d=Get-Item C:\\Windows\\MEMORY.DMP -ErrorAction SilentlyContinue; \
            $r.memoryDump=if ($d) { UnixMs $d.LastWriteTimeUtc } else { $null }; \
            $r.elapsed=$w.Elapsed.TotalSeconds; $r | ConvertTo-Json -Depth 6 -Compress
            """

    func probes(kind: Plan.Kind) async throws {
        let slept = (ContinuousClock.now - cycleClocks.continuous) - (SuspendingClock.now - cycleClocks.suspending)
        if slept > .seconds(1) {
            // The worker sets the guest's clock after a sleep (ADR-0109 point 6).
            try await Task.sleep(for: .seconds(10), clock: .suspending)
        }
        let gateway =
            (try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.gateway)) ?? ""
        var server: ByteServer?
        do {
            server = try ByteServer(size: Plan.fetchBytes, address: gateway)
        } catch {
            fail(.network, "no server on the gateway \(gateway.isEmpty ? "the guest named none" : gateway): \(error)")
        }
        defer { server?.stop() }
        let url = server.map { "http://\(gateway):\($0.port)/" } ?? ""
        let screenshot = try await takesAScreenshot()
        if screenshot == nil {
            fail(.display, "no screenshot")
        }
        let last = checkpoint.events
        let script =
            "$u='\(url)'; $ls=\(last.flatMap { Int64(exactly: $0.system) } ?? -1); "
            + "$la=\(last.flatMap { Int64(exactly: $0.application) } ?? -1); " + Self.probeScript
        let sent = Date.now
        let result = try? environment.exec(
            name, ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script])
        let received = Date.now
        guard let result, result.exitCode == 0,
            let probe = try? JSONDecoder().decode(Plan.Probe.self, from: result.standardOutput)
        else {
            let output =
                result.map { String(decoding: $0.standardError + $0.standardOutput, as: UTF8.self) } ?? "no answer"
            fail(
                .agent, "the probe did not run: exit \(result?.exitCode.map(String.init) ?? "-"), \(output.prefix(300))"
            )
            return
        }
        let mac = try windows.configuration().network?.macAddress.description ?? ""
        let first = current.phase == selection.first?.id && current.index == 1
        let judgement = Plan.judge(
            probe,
            against: Plan.Expectation(
                kind: kind, bootTime: checkpoint.bootTime, macAddress: mac, marker: checkpoint.marker,
                pendingMarker: checkpoint.pendingMarker, uuid: checkpoint.uuid, events: checkpoint.events,
                dumps: checkpoint.dumps, memoryDump: checkpoint.memoryDump, sent: sent, received: received,
                screenshot: screenshot, endedASession: current.signedIn || first))
        current.findings += judgement.findings
        current.notes +=
            judgement.notes + judgement.known.map { "known: \($0)" }
            + judgement.recorded.prefix(20).map { "recorded: \($0)" }
        for dump in probe.minidumps where !checkpoint.dumps.contains(dump) {
            copiesOut("C:\\Windows\\Minidump\\\(dump)", to: "dumps")
        }
        try movesTheMarker(probe.marker)
        if let ids = Plan.nextIDs(after: probe) {
            checkpoint.events = ids
        } else {
            fail(
                .agent,
                "the probe's newest record ids, \(probe.events.system.newest) and \(probe.events.application.newest), "
                    + "are out of range")
        }
        checkpoint.bootTime = probe.boot
        checkpoint.uuid = checkpoint.uuid ?? probe.uuid
        checkpoint.dumps = probe.minidumps
        checkpoint.memoryDump = probe.memoryDump ?? checkpoint.memoryDump
    }

    // marker.next replaces marker.bin only once the checkpoint on disk names it too; that write leaves the rest of
    // the cycle out, so a cut cycle is judged again in full.
    func movesTheMarker(_ marker: Plan.Probe.Marker) throws {
        (checkpoint.marker, checkpoint.pendingMarker) = Plan.markersBeforeTheMove(
            marker, marker: checkpoint.marker, pending: checkpoint.pendingMarker)
        if var written = saved {
            (written.marker, written.pendingMarker) = (checkpoint.marker, checkpoint.pendingMarker)
            written.written = .now
            try save(written)
        }
        let moved = try? environment.exec(
            name, ["cmd.exe", "/c", "move /y \(Self.work)\\marker.next \(Self.work)\\marker.bin"])
        guard let moved, moved.exitCode == 0 else {
            let output = moved.map { String(decoding: $0.standardError + $0.standardOutput, as: UTF8.self) } ?? ""
            fail(.disk, "marker.next did not replace marker.bin: \(output.prefix(200))")
            return
        }
        checkpoint.marker = marker.written
        checkpoint.pendingMarker = nil
    }

    // After a Shift key, since Windows turns its display off after 5 minutes.
    func takesAScreenshot() async throws -> Plan.Screenshot? {
        _ = try? environment.run(environment.cli, "vm", "key", name, "shift")
        try await Task.sleep(for: .seconds(2), clock: .suspending)
        let file = folder.appending(path: "screen.png")
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? environment.run(environment.cli, "vm", "screenshot", name, "--output", file.path)) != nil,
            let image = CGImageSourceCreateWithURL(file as CFURL, nil).flatMap({
                CGImageSourceCreateImageAtIndex($0, 0, nil)
            })
        else { return nil }
        return Plan.Screenshot(width: image.width, height: image.height, isOneColour: Self.isOneColour(image))
    }

    static func isOneColour(_ image: CGImage) -> Bool {
        let (width, height) = (image.width, image.height)
        var pixels = [UInt32](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, let first = pixels.first else { return true }
        return pixels.allSatisfy { $0 == first }
    }

    func copiesOut(_ path: String, to subfolder: String) {
        let destination = folder.appending(path: subfolder, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        if let failure = environment.failure(["vm", "copy", "\(name):\(path)", destination.path]) {
            note("\(path) was not copied out: \(failure.prefix(200))")
        }
    }

    // MARK: - The host

    func checksTheHost() {
        if let pid = try? environment.daemonProcessIdentifier(), let before = checkpoint.daemon, pid != before {
            let reports = HostReads.crashReports(since: checkpoint.report.started).filter { $0.hasPrefix("osmatesd") }
            fail(
                .daemon,
                "osmatesd \(before) became \(pid) on its own"
                    + (reports.isEmpty ? "" : "; crash reports \(reports.joined(separator: ", "))"))
            checkpoint.daemon = pid
            checkpoint.report.daemonRestarts.unplanned += 1
        }
        for report in HostReads.crashReports(since: checkpoint.report.started)
        where !checkpoint.crashReports.contains(report) {
            fail(.crash, "~/Library/Logs/DiagnosticReports/\(report)")
            checkpoint.crashReports.append(report)
        }
        guard let id = try? windows.configuration().id, let worker = environment.workers(of: id).first else { return }
        let listing = (try? environment.run(URL(filePath: "/usr/bin/pmset"), "-g", "assertions")) ?? ""
        if !PowerAssertions.workerKeepsAwake(in: listing, for: worker).contains(where: {
            $0.contains("while \(name) runs")
        }) {
            fail(.keepAwake, "worker \(worker) holds no assertion that keeps the Mac awake while \(name) runs")
        }
    }

    // Free space under the bound, or the machine held for the volume's room, stops the run as the host's.
    func checksTheHostsRoom() throws {
        if let free = HostReads.freeBytes(), free < Plan.interruptBelowBytes {
            throw Interrupted(description: "the library's volume has \(free / 1_000_000_000) GB free")
        }
        if let status = try environment.status(of: try windows.spec), status.state == .paused {
            throw Interrupted(description: "\(name) is paused: \(status.detail ?? "no detail")")
        }
    }

    // osmatesd ends and launchd starts it again; the machine keeps its worker and its agent answers within a minute.
    func restartsTheDaemon(phase: String) async throws {
        let key = Plan.daemonRestartKey(phase: phase)
        do {
            let id = try windows.configuration().id
            let worker = environment.workers(of: id).first
            try environment.killDaemon()
            checkpoint.daemon = try environment.daemonProcessIdentifier()
            checkpoint.daemonRestarts.append(key)
            checkpoint.report.daemonRestarts.planned += 1
            let state = try environment.status(of: try windows.spec)?.state
            if state != .running {
                fail(.daemon, "after osmatesd's restart \(name) is \(state?.rawValue ?? "not listed")")
            }
            if environment.workers(of: id).first != worker {
                fail(.daemon, "osmatesd's restart changed the worker from \(worker.map(String.init) ?? "none")")
            }
            if !(try await answers(within: Plan.Bounds.daemonRestart)) {
                fail(.daemon, "the agent did not answer within 60 s of osmatesd's restart")
            }
            note("osmatesd restarted on purpose (\(key))")
        } catch let error where !Self.isCancellation(error) {
            checkpoint.daemonRestarts.append(key)
            fail(.daemon, "osmatesd's restart failed: \(error)")
        }
    }

    // The first 5 failing cycles keep a diagnostics archive beside their dumps and logs.
    func keepsWhatFailed() {
        guard checkpoint.diagnostics < Plan.maximumDiagnostics else { return }
        checkpoint.diagnostics += 1
        let destination = folder.appending(
            path: "failures/\(current.phase)-\(current.index)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        if let failure = environment.failure(
            ["diagnostics", name, "--last", "1h", "--output", destination.path])
        {
            note("no diagnostics: \(failure.prefix(200))")
        }
    }

    // MARK: - The feature update

    // Windows Setup's in-place upgrade from the base's own ISO, offline, as Microsoft documents reinstalling with media
    // that keeps files and apps (ADR-0118 point 9).
    func updatesTheFeatures(from step: Plan.UpdateStep?) async throws {
        let iso = try #require(settings.iso)
        let image = "\(Self.work)\\\(iso.lastPathComponent)"
        let spec = try windows.spec
        var result = checkpoint.report.featureUpdate ?? Plan.UpdateResult(outcome: .failed)
        if step == nil {
            result = Plan.UpdateResult(
                outcome: .failed, buildBefore: try WindowsServicing.build(of: name, in: environment),
                editionBefore: try edition())
            checkpoint.installDate = try installDate()
            checkpoint.diskBefore = WindowsLibrary.unsharedBytes(of: try windows.bundle.rootDisk).map(Int64.init)
            checkpoint.guestFreeBefore = try guestFree()
            try environment.run(
                environment.cli, "vm", "copy", iso.path, "\(name):\(Self.work)\\", timeout: Plan.Bounds.isoCopy)
            checkpoint.report.featureUpdate = result
            checkpoint.update = .copied
            try write()
        }
        if step == nil || step == .copied {
            let (drive, index) = try setupImage(image, edition: result.editionBefore)
            let (scan, written) = try await setup(
                drive: drive, arguments: "/imageindex \(index) /compat scanonly", result: "scan.txt",
                within: Plan.Bounds.setupScan)
            let free = (try? guestFree()) ?? 0
            note("Setup's scan: \(scan.map(String.init(describing:)) ?? "no code"); C: has \(free / 1_000_000) MB free")
            switch scan {
            case .proceeds?:
                break
            case .refused(let code, let reason)?:
                copiesOut("C:\\$WINDOWS.~BT\\Sources\\Panther", to: "setup/panther")
                result.outcome = .refused
                result.code = Plan.hex(code)
                result.detail =
                    "Windows Setup refused the in-place upgrade: \(reason); its compat data is in setup/panther"
                checkpoint.report.featureUpdate = result
                removesTheImage(image)
                return
            case .failed(let code, let reason)?:
                copiesOut("C:\\$WINDOWS.~BT\\Sources\\Panther", to: "setup/panther")
                result.code = Plan.hex(code)
                result.detail = reason
                checkpoint.report.featureUpdate = result
                fail(.update, "Setup's scan answered \(Plan.hex(code)): \(reason)")
                removesTheImage(image)
                return
            case nil:
                fail(
                    .update,
                    written.isEmpty
                        ? "Setup's scan wrote no code within 30 minutes" : "Setup's scan wrote \(written), no code")
                checkpoint.report.featureUpdate = result
                removesTheImage(image)
                return
            }
            checkpoint.update = .scanned
            try write()
        }
        if step != .started {
            let (drive, index) = try setupImage(image, edition: result.editionBefore)
            _ = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "$null=New-Item -ItemType Directory -Force \(Self.work)\\post,\(Self.work)\\rollback; "
                    + "Remove-Item \(Self.work)\\upgraded.txt,\(Self.work)\\rolledback.txt,\(Self.work)\\upgrade.txt "
                    + "-ErrorAction SilentlyContinue; "
                    + "Set-Content \(Self.work)\\post\\setupcomplete.cmd 'echo upgraded> \(Self.work)\\upgraded.txt' "
                    + "-Encoding ASCII; "
                    + "Set-Content \(Self.work)\\rollback\\setuprollback.cmd "
                    + "'echo rolledback> \(Self.work)\\rolledback.txt' -Encoding ASCII")
            checkpoint.mark = try environment.lastEvent(of: name)
            checkpoint.updateStarted = .now
            checkpoint.update = .started
            try write()
            try startsSetup(
                drive: drive,
                arguments: "/imageindex \(index) /postoobe \(Self.work)\\post /postrollback \(Self.work)\\rollback "
                    + "/postrollbackcontext system /copylogs \(Self.work)\\setup-logs",
                result: "upgrade.txt")
        }
        let started = checkpoint.updateStarted ?? .now
        var read = ""
        var markers: Plan.UpgradeMarkers? = Plan.UpgradeMarkers("")
        var look = Plan.UpdateLook.going
        let done = try await environment.eventually(timeout: Plan.Bounds.featureUpdate, every: .seconds(30)) {
            look = Plan.looksAtTheUpdate((try? environment.status(of: spec))?.state) {
                guard
                    let text = try? environment.guestOutput(
                        name, "powershell.exe", "-NoProfile", "-Command",
                        "$u=Test-Path \(Self.work)\\upgraded.txt; $b=Test-Path \(Self.work)\\rolledback.txt; "
                            + "$c=Get-Content \(Self.work)\\upgrade.txt -ErrorAction SilentlyContinue; \"$u $b $c\"")
                else { return false }
                read = text
                markers = Plan.UpgradeMarkers(text)
                return markers?.ended == true
            }
            return look.endsTheWait
        }
        if look == .off {
            markers = nil
        }
        let mark = checkpoint.mark ?? 0
        let events = (try? environment.events(of: name, after: mark)) ?? []
        result.restarts = events.count { $0.contains("the guest restarted") }
        checkpoint.restartsCounted += result.restarts ?? 0
        for line in events where line.contains("Windows' screen showed") {
            fail(.bugcheck, line)
        }
        result.minutes = Date.now.timeIntervalSince(started) / 60
        result.outcome = Plan.upgradeOutcome(markers, done: done)
        if result.outcome != .upgraded {
            result.code = markers?.code.flatMap(Plan.SetupResult.init(hex:)).map { Plan.hex($0.code) }
            fail(
                .update,
                "the upgrade ended \(result.outcome.rawValue) after \(Int(result.minutes ?? 0)) minutes: "
                    + (markers == nil
                        ? "OSMates turned the machine off" : read.isEmpty ? "the guest never answered" : read))
            for (path, subfolder) in [
                ("C:\\$WINDOWS.~BT\\Sources\\Panther", "setup/panther"),
                ("C:\\$WINDOWS.~BT\\Sources\\Rollback", "setup/rollback"),
                ("\(Self.work)\\setup-logs", "setup/logs"),
            ] {
                copiesOut(path, to: subfolder)
            }
            checkpoint.report.featureUpdate = result
            if markers == nil {
                throw Ended(check: .update, description: "OSMates turned \(name) off during the upgrade")
            }
            if !(try await answers(within: Plan.Bounds.agent)) {
                try await recovers()
            }
            removesTheImage(image)
            return
        }
        try await checksTheUpgrade(&result)
        if let before = checkpoint.diskBefore,
            let after = WindowsLibrary.unsharedBytes(of: try windows.bundle.rootDisk)
        {
            result.growth = Int64(after) - before
        }
        if let before = checkpoint.guestFreeBefore, let after = try guestFree() {
            result.guestUsed = before - after
        }
        checkpoint.report.featureUpdate = result
        removesTheImage(image)
        try await probes(kind: .featureUpdate)
        checksTheHost()
    }

    func checksTheUpgrade(_ result: inout Plan.UpdateResult) async throws {
        let after = try WindowsServicing.build(of: name, in: environment)
        result.buildAfter = after
        if after != result.buildBefore {
            fail(.update, "Windows is at \(after) after the upgrade, not \(result.buildBefore ?? "")")
        }
        let installed = try installDate()
        if installed <= (checkpoint.installDate ?? .max) {
            fail(.update, "InstallDate did not move")
        }
        let facts = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "\"$(Test-Path C:\\Windows.old) $(Confirm-SecureBootUEFI) $((Get-Tpm).TpmReady)\"")
        let words = facts.split(separator: " ").map(String.init)
        for (index, what) in ["C:\\Windows.old", "Secure Boot", "the TPM"].enumerated()
        where words.count <= index || words[index] != "True" {
            fail(.update, "after the upgrade \(what) is not there or not on: \(facts)")
        }
        result.editionAfter = try edition()
        if result.editionAfter != result.editionBefore {
            fail(
                .update,
                "the edition after the upgrade is \(result.editionAfter ?? ""), not \(result.editionBefore ?? "unread")"
            )
        }
        let agent = try environment.info(of: name).agent?.identity?.description
        let bundled = try environment.appAgent(for: .windows)
        if agent != bundled {
            fail(.update, "the agent is \(agent ?? "unknown") after the upgrade, not \(bundled)")
        }
        try await comparesTheDevices()
        _ = try environment.guestOutput(name, WindowsRun.noAutomaticUpdates)
    }

    // The ISO mounted, also again after a resume, and the index of the clone's edition in it.
    func setupImage(_ image: String, edition: String?) throws -> (drive: String, index: Int) {
        let drive = try mounts(image)
        return (drive, try Plan.imageIndex(in: try images(on: drive), edition: edition ?? ""))
    }

    func edition() throws -> String {
        try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion').EditionID")
    }

    func mounts(_ image: String) throws -> String {
        try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "$i=Get-DiskImage -ImagePath '\(image)'; if (-not $i.Attached) { $i=Mount-DiskImage -ImagePath "
                + "'\(image)' -PassThru }; ($i | Get-Volume).DriveLetter")
    }

    func images(on drive: String) throws -> [Plan.WindowsImage] {
        let output = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "$w='\(drive):\\sources\\install.wim'; if (-not (Test-Path $w)) { $w='\(drive):\\sources\\install.esd' }; "
                + "ConvertTo-Json -Compress @(Get-WindowsImage -ImagePath $w | "
                + "% { $i=Get-WindowsImage -ImagePath $w -Index $_.ImageIndex; "
                + "@{index=[int]$i.ImageIndex; name=[string]$i.ImageName; edition=[string]$i.EditionId} })")
        return try JSONDecoder().decode([Plan.WindowsImage].self, from: Data(output.utf8))
    }

    // setup.exe in a detached wrapper that writes its exit code as 8 hex digits, which setup.exe gives as a negative
    // Int32.
    func startsSetup(drive: String, arguments: String, result: String) throws {
        let options = "/auto upgrade /quiet /eula accept /dynamicupdate disable \(arguments)"
        _ = try environment.detach(
            name,
            [
                "powershell.exe", "-NoProfile", "-Command",
                "Remove-Item \(Self.work)\\\(result) -ErrorAction SilentlyContinue; "
                    + "$p=Start-Process -FilePath '\(drive):\\setup.exe' -ArgumentList '\(options)' -Wait -PassThru; "
                    + "Set-Content \(Self.work)\\\(result) ('{0:X8}' -f $p.ExitCode) -Encoding ASCII",
            ])
    }

    func setup(drive: String, arguments: String, result: String, within bound: Duration) async throws
        -> (result: Plan.SetupResult?, written: String)
    {
        try startsSetup(drive: drive, arguments: arguments, result: result)
        var code = ""
        _ = try await environment.eventually(timeout: bound, every: .seconds(10)) {
            code = (try? environment.guestOutput(name, "cmd.exe", "/c", "type \(Self.work)\\\(result)")) ?? code
            return !code.isEmpty
        }
        return (Plan.SetupResult(hex: code), code)
    }

    func removesTheImage(_ image: String) {
        _ = try? environment.exec(
            name,
            [
                "powershell.exe", "-NoProfile", "-Command",
                "Dismount-DiskImage -ImagePath '\(image)' -ErrorAction SilentlyContinue | Out-Null; "
                    + "Remove-Item '\(image)' -Force -ErrorAction SilentlyContinue",
            ])
    }

    func installDate() throws -> Int64 {
        Int64(
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "(Get-CimInstance Win32_OperatingSystem).InstallDate.ToFileTimeUtc()")) ?? 0
    }

    // nil for what is no count of bytes.
    func guestFree() throws -> Int64? {
        Int64(try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", "(Get-PSDrive C).Free"))
            .flatMap { $0 >= 0 ? $0 : nil }
    }

    func comparesTheDevices() async throws {
        let devices = try await WindowsLibrary.devices(of: name, in: environment)
        let difference = WindowsBaseManifest.deviceDifference(checkpoint.devices ?? [], devices)
        if !difference.isEmpty {
            fail(.devices, "the devices differ from the run's first read: \(difference.joined(separator: "; "))")
        }
    }

    // MARK: - The cumulative update

    // The pinned update staged with DISM as servicing-stop stages it, then a restart applies it (ADR-0060).
    func installsTheCumulativeUpdate(from step: Plan.UpdateStep?) async throws {
        let folder = try #require(settings.update, "make soak sets OSMATES_WINDOWS_UPDATE")
        let pin = try String(contentsOf: folder.appending(path: "build.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if step != .started {
            let before = try WindowsServicing.build(of: name, in: environment)
            var result = Plan.UpdateResult(outcome: .failed, buildBefore: before)
            guard WindowsServicing.isOlder(before, than: pin) else {
                result.detail = "Windows is at \(before), not older than the pin \(pin)"
                checkpoint.report.cumulativeUpdate = result
                fail(.update, "\(result.detail ?? ""): update the pin in scripts/test/fetch-test-tools.sh")
                return
            }
            let packages = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "msu" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            checkpoint.report.cumulativeUpdate = result
            do {
                try WindowsServicing.stage(packages, on: name, in: environment)
                try await WindowsServicing.waitForTheStaging(on: name, in: environment)
            } catch {
                fail(.update, "DISM did not stage the update: \(error)")
                return
            }
            checkpoint.mark = try environment.lastEvent(of: name)
            checkpoint.updateStarted = .now
            checkpoint.update = .started
            try write()
            _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
        }
        var result = checkpoint.report.cumulativeUpdate ?? Plan.UpdateResult(outcome: .failed)
        let spec = try windows.spec
        var look = Plan.UpdateLook.going
        let answered = try await environment.eventually(timeout: Plan.Bounds.cumulativeUpdate, every: .seconds(10)) {
            look = Plan.looksAtTheUpdate((try? environment.status(of: spec))?.state) {
                (try? environment.guestOutput(name, "cmd.exe", "/c", "ver"))?.contains("Microsoft Windows") == true
                    && (try? WindowsServicing.rebootPending(name, in: environment)) == false
            }
            return look.endsTheWait
        }
        let events = (try? environment.events(of: name, after: checkpoint.mark ?? 0)) ?? []
        result.restarts = events.count { $0.contains("the guest restarted") }
        checkpoint.restartsCounted += result.restarts ?? 0
        result.minutes = Date.now.timeIntervalSince(checkpoint.updateStarted ?? .now) / 60
        if look == .off {
            result.outcome = .failed
            checkpoint.report.cumulativeUpdate = result
            fail(
                .update,
                "the update ended failed after \(Int(result.minutes ?? 0)) minutes: OSMates turned the machine off")
            throw Ended(check: .update, description: "OSMates turned \(name) off during the update")
        }
        guard answered else {
            result.outcome = .timedOut
            checkpoint.report.cumulativeUpdate = result
            fail(.update, "the agent did not answer without a pending restart within 60 minutes; \(screen())")
            try await recovers()
            return
        }
        result.buildAfter = try WindowsServicing.build(of: name, in: environment)
        result.outcome = result.buildAfter == pin ? .installed : .failed
        if result.buildAfter != pin {
            fail(.update, "Windows is at \(result.buildAfter ?? "") after the update, not the pin's \(pin)")
        }
        checkpoint.report.cumulativeUpdate = result
        _ = try? environment.exec(name, ["cmd.exe", "/c", "rmdir /s /q C:\\osmates-update"])
        try await comparesTheDevices()
        try await probes(kind: .cumulativeUpdate)
        checksTheHost()
    }

    // MARK: - Displays

    // The clone with its window, then a Debian Xfce desktop from the catalog on each engine, one at a time and each
    // deleted after; the clone then starts again without its window for the end checks. A cut cycle's desktops go
    // first (ADR-0245).
    func checksTheDisplaySizes() async throws {
        let check = DisplaySizesRun(environment: environment)
        let desktops = [DisplaySizeCheck.Machine.linuxEngine, .linuxVirtualization].map {
            (machine: $0, name: "\(name)-\($0.rawValue)")
        }
        for desktop in desktops {
            environment.delete(desktop.name)
        }
        await check.checks(.windowsEngine, named: name, restoring: true)
        for desktop in desktops {
            do {
                try check.makesADesktop(desktop.name, on: desktop.machine.engine)
                await check.checks(desktop.machine, named: desktop.name, restoring: false)
            } catch {
                fail(.displaySize, "\(desktop.machine): \(desktop.name) could not be made: \(error)")
            }
            environment.delete(desktop.name)
        }
        checkpoint.report.displaySizes = check.pairs
        current.findings += check.findings
        current.notes += check.notes
        try await windows.startsAlone(name, windows.windowOptions + ["--wait", "agent"])
        try await windows.answers()
    }

    // MARK: - The end

    func endChecks() async throws {
        let scan = try environment.exec(name, ["chkdsk.exe", "C:", "/scan"])
        if scan.exitCode != 0 {
            let output = String(decoding: scan.standardOutput, as: UTF8.self)
            fail(.end, "chkdsk C: /scan ended \(scan.exitCode.map(String.init) ?? "-"): \(output.suffix(300))")
        }
        let health = try environment.exec(name, ["DISM.exe", "/Online", "/Cleanup-Image", "/CheckHealth"])
        let healthOutput = String(decoding: health.standardOutput, as: UTF8.self)
        if health.exitCode != 0 || !healthOutput.contains("No component store corruption detected") {
            fail(.end, "DISM /CheckHealth: \(healthOutput.suffix(300))")
        }
        try await comparesTheDevices()
        current.findings += Plan.auditFindings(start: checkpoint.auditProblems ?? [], end: try auditProblems())
        let restarted = try environment.auditRecords(of: name).count { $0.op == "restarted" }
        if restarted < checkpoint.restartsCounted {
            fail(
                .audit,
                "the trail has \(restarted) restarted records for the \(checkpoint.restartsCounted) restarts seen")
        }
        checkpoint.report.windowsAfter = try WindowsServicing.build(of: name, in: environment)
        let log = (try? environment.run(environment.cli, "vm", "logs", name, "--source", "worker")) ?? ""
        if let limits = log.range(of: "Hypervisor.framework on this Mac:", options: .backwards) {
            checkpoint.report.hypervisorLimits = String(log[limits.lowerBound...].prefix { $0 != "\n" })
        }
        let hours = max(1, min(168, Int((Date.now.timeIntervalSince(checkpoint.report.started) / 3600).rounded(.up))))
        let diagnostics = folder.appending(path: "diagnostics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: diagnostics, withIntermediateDirectories: true)
        if let failure = environment.failure(["diagnostics", name, "--last", "\(hours)h", "--output", diagnostics.path])
        {
            fail(.end, "osmates diagnostics did not write its archive: \(failure.prefix(300))")
        }
    }

    func auditProblems() throws -> [AuditProblem] {
        struct Verified: Decodable {
            struct Trail: Decodable { var problems: [AuditProblem] }
            var trail: Trail
        }
        let verified = try IntegrationEnvironment.finished(environment.cli, ["audit", "verify", "--json"])
        return try JSONDecoder().decode(Verified.self, from: verified.outputData).trail.problems
    }

    // MARK: - Finishing

    // report.json, junit.xml and record.json in the run's folder; the clone goes, or stays stopped with
    // OSMATES_KEEP_FAILED_MACHINES=1 after a failure.
    func finish() throws -> Plan.Report {
        checkpoint.report.conclude(at: .now)
        checkpoint.finished = true
        try write()
        let report = checkpoint.report
        try report.encoded().write(to: folder.appending(path: "report.json"), options: .atomic)
        try report.junit.xml().write(to: folder.appending(path: "junit.xml"), options: .atomic)
        let record = Plan.Record(report: report)
        let recordFile = folder.appending(path: "record.json")
        try record.encoded().write(to: recordFile, options: .atomic)
        environment.remove(name)
        let tree = (try? Tree.read(app: environment.app))?.version ?? report.version
        print(
            "Release soak \(report.run): \(report.result?.rawValue ?? "unknown") with "
                + "\(report.allFindings.count) findings in \(report.cycles.count) cycles; \(recordFile.path) "
                + (record.isRecordable(version: tree)
                    ? "can be recorded: scripts/release/release-soak.sh record \(folder.path)"
                    : "is no release's record"))
        for summary in report.phases {
            let agent = summary.agent.map {
                String(format: "agent p50 %.0f s, p95 %.0f s, max %.0f s", $0.p50, $0.p95, $0.max)
            }
            print(
                "Release soak \(summary.id): \(summary.cycles) cycles, \(summary.failures) failed; \(agent ?? "no times")."
            )
        }
        return report
    }
}

struct Tree {
    var commit: String
    var clean: Bool
    var version: String
    var appVersion: String

    static func read(app: URL) throws -> Tree {
        let repository = IntegrationEnvironment.repository
        let commit = try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/git"), ["-C", repository.path, "rev-parse", "HEAD"]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        // release.sh's CODE_INPUTS, what a record vouches for (ADR-0118).
        let clean = try IntegrationEnvironment.finished(
            URL(filePath: "/bin/bash"),
            [
                "-c",
                "source scripts/release/release.sh && git diff --quiet HEAD -- \"${CODE_INPUTS[@]}\" && "
                    + "test -z \"$(git ls-files --others --exclude-standard -- \"${CODE_INPUTS[@]}\")\"",
            ], in: repository
        ).worked
        let settings = try String(
            contentsOf: repository.appending(path: "Configs/Shared.xcconfig"), encoding: .utf8)
        let version =
            settings.split(separator: "\n").lazy.compactMap { line in
                line.firstMatch(of: /^MARKETING_VERSION *= *(\S+)/).map { String($0.1) }
            }.first ?? ""
        let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
        return Tree(
            commit: commit, clean: clean, version: version,
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "")
    }

    static func read(soaking app: URL) throws -> Tree {
        let tree = try read(app: app)
        guard tree.appVersion == tree.version else {
            throw UnmetNeed(
                description: "\(app.path) is OSMates \(tree.appVersion), and this tree's MARKETING_VERSION "
                    + "is \(tree.version): soak the release of this tree's version, or check out its tag")
        }
        return tree
    }
}

// What both soaks' checkpoints share, for finding the latest run and abandoning it.
protocol SoakCheckpoint: Decodable {
    associatedtype Report: SoakReport
    var report: Report { get set }
    var finished: Bool { get set }
    var written: Date { get set }
    func encoded() throws -> Data
}

protocol SoakReport {
    var run: String { get }
    var machine: String { get }
    var findings: [ReleaseSoakPlan.Finding] { get set }
    var wasAbandoned: Bool { get set }
    mutating func conclude(at date: Date)
}

extension ReleaseSoakPlan.Checkpoint: SoakCheckpoint {}
extension ReleaseSoakPlan.Report: SoakReport {}
extension WeekSoakPlan.Checkpoint: SoakCheckpoint {}
extension WeekSoakPlan.Report: SoakReport {}

// What the soak reads of the Mac: its facts for the record, its boot, its room, load and reports.
enum HostReads {
    static func string(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func value<T: BitwiseCopyable>(_ name: String, _ initial: T) -> T? {
        var value = initial
        var size = MemoryLayout<T>.size
        let read = withUnsafeMutableBytes(of: &value) { sysctlbyname(name, $0.baseAddress, &size, nil, 0) }
        return read == 0 ? value : nil
    }

    static func host() -> ReleaseSoakPlan.Host {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let macOS =
            "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion) (\(string("kern.osversion") ?? "?"))"
        return ReleaseSoakPlan.Host(
            chip: string("machdep.cpu.brand_string") ?? "unknown", model: string("hw.model") ?? "unknown",
            cores: ProcessInfo.processInfo.processorCount, memory: ProcessInfo.processInfo.physicalMemory,
            macOS: macOS, name: ProcessInfo.processInfo.hostName, user: NSUserName())
    }

    static func freeBytes() -> Int64? {
        let values = try? WindowsLibrary.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static func sample(into cycle: inout ReleaseSoakPlan.Cycle) {
        cycle.load = load()
        cycle.swapUsed = swapUsed()
        cycle.free = freeBytes()
        cycle.thermal = thermal()
    }

    static func load() -> Double? {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) == 3 ? loads[0] : nil
    }

    static func swapUsed() -> UInt64? {
        value("vm.swapusage", xsw_usage()).map { $0.xsu_used }
    }

    static func thermal() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    // Reports of OSMates' own processes since the run began.
    static func crashReports(since date: Date) -> [String] {
        reports(in: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/DiagnosticReports"))
            .filter { name, modified in
                name.hasSuffix(".ips") && modified > date
                    && ["osmatesd", "OSMatesWorker", "osmates-", "OSMates-"].contains { name.hasPrefix($0) }
            }.map(\.name).sorted()
    }

    // Kernel panics, which a restart of the Mac leaves; root:_analyticsusers 0770 and readable by an administrator.
    static func panics(since date: Date) -> [String] {
        reports(in: URL(filePath: "/Library/Logs/DiagnosticReports")).filter { name, modified in
            name.hasSuffix(".panic") && modified > date
        }.map(\.name).sorted()
    }

    static func reports(in folder: URL) -> [(name: String, modified: Date)] {
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.map { file in
            (
                file.lastPathComponent,
                (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
            )
        }
    }
}
