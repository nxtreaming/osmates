import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesPlatform
import OSMatesTesting
import Synchronization
import Testing

// The week's soak's clone and Mac (ADR-0211), used from the test's task alone.
final class WeekSoakRun: WeekSoakMachine {
    typealias Plan = WeekSoakPlan
    typealias Finding = WeekSoakPlan.Finding

    struct Settings {
        var isEnabled: Bool
        var hours: String?
        var folder: URL
        var iso: URL?
        var base: String
        var build: ReleaseSoakPlan.Build

        static var current: Settings {
            Settings(
                isEnabled: IntegrationEnvironment.setting("OSMATES_SOAK_WEEK") == "1",
                hours: IntegrationEnvironment.setting("OSMATES_SOAK_WEEK_HOURS"),
                folder: IntegrationEnvironment.setting("OSMATES_SOAK_FOLDER").map { URL(filePath: $0) }
                    ?? IntegrationEnvironment.repository.appending(path: ".build/soak-week"),
                iso: IntegrationEnvironment.setting("OSMATES_WINDOWS_ISO").map { URL(filePath: $0) },
                base: IntegrationEnvironment.setting("OSMATES_WINDOWS_BASE") ?? "auto",
                build: IntegrationEnvironment.setting("OSMATES_SOAK_BUILD") == "installed" ? .installed : .release)
        }
    }

    // The latest memory pressure dispatch told, for the floor (ADR-0170).
    final class Pressure: Sendable {
        let level = Mutex<MemoryPressureLevel?>(nil)
    }

    static let work = "C:\\osmates-week"
    static let share = "week"

    let environment: IntegrationEnvironment
    let windows: WindowsRun
    let folder: URL
    let hours: Int
    private let pressure = Pressure()
    private let pressureSource = DispatchMemoryPressure()
    private var pressureTask: Task<Void, Never>?
    private var clocks = (suspending: SuspendingClock.now, continuous: ContinuousClock.now)

    var name: String { windows.name }
    var shareFolder: URL { folder.appending(path: "share", directoryHint: .isDirectory) }

    private init(environment: IntegrationEnvironment, windows: WindowsRun, folder: URL, hours: Int) {
        self.environment = environment
        self.windows = windows
        self.folder = folder
        self.hours = hours
        pressureTask = Task { [levels = pressureSource.levels, pressure] in
            for await level in levels {
                pressure.level.withLock { $0 = level }
            }
        }
    }

    deinit {
        pressureTask?.cancel()
    }

    // MARK: - Preparing

    // Any other unfinished run is abandoned before a new one starts.
    static func prepare(in environment: IntegrationEnvironment) async throws -> (WeekSoakRun, WeekSoak) {
        let settings = Settings.current
        let hours = try Plan.hours(settings.hours)
        let iso = try #require(settings.iso, "make soak-week sets OSMATES_WINDOWS_ISO")
        let tree = try Tree.read(soaking: environment.app)
        let hostSession = try #require(HostReads.string("kern.bootsessionuuid"), "kern.bootsessionuuid")
        let inputs = try await WindowsLibrary.inputs(iso: iso)
        let asked = Plan.Request(
            commit: tree.commit, clean: tree.clean, build: settings.build, app: environment.app.path, hours: hours)
        try FileManager.default.createDirectory(at: settings.folder, withIntermediateDirectories: true)
        var abandoned: [ReleaseSoakPlan.Abandoned] = []
        if let latest = ReleaseSoakRun.latest(Plan.Checkpoint.self, in: settings.folder) {
            let (folder, checkpoint) = latest
            let kept: ReleaseSoakPlan.Clone =
                try checkpoint.finished ? .kept : ReleaseSoakRun.clone(checkpoint.report.machine, in: environment)
            switch Plan.resumption(of: checkpoint, asked: asked, hostSession: hostSession, clone: kept) {
            case .continue(let restarted):
                try preflight(environment, own: checkpoint.report.machine)
                let panics = restarted ? HostReads.panics(since: checkpoint.written) : []
                return try await resume(
                    Plan.resumed(checkpoint, asked: asked, hostSession: hostSession, panics: panics, at: .now),
                    in: folder, environment: environment, iso: iso, inputs: inputs, restarted: restarted)
            case .abandon(let reason):
                abandoned.append(abandon(checkpoint, in: folder, reason, environment: environment))
            case .finished:
                break
            }
        }
        try preflight(environment, own: nil)
        return try await begin(
            environment: environment, settings: settings, iso: iso, inputs: inputs, hours: hours, tree: tree,
            hostSession: hostSession, abandoned: abandoned)
    }

    static func preflight(_ environment: IntegrationEnvironment, own: String?) throws {
        let unmet = try ReleaseSoakRun.hostNeeds(
            environment, memory: Plan.minimumMemory, free: Plan.minimumFreeBytes,
            beside: "beside the base, for the clone's week", own: own)
        guard unmet.isEmpty else {
            throw UnmetNeed(description: "the week's soak needs " + unmet.joined(separator: "; "))
        }
    }

    static func begin(
        environment: IntegrationEnvironment, settings: Settings, iso: URL, inputs: WindowsBaseManifest.Inputs,
        hours: Int, tree: Tree, hostSession: String, abandoned: [ReleaseSoakPlan.Abandoned]
    ) async throws -> (WeekSoakRun, WeekSoak) {
        let id = String(UUID().uuidString.prefix(6).lowercased())
        let folder = settings.folder.appending(path: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let windows = WindowsRun(environment: environment, mode: .base, iso: iso, inputs: inputs, name: "it-week-\(id)")
        windows.windowless = true
        try windows.cloneTheBase(settings.base)
        let run = WeekSoakRun(environment: environment, windows: windows, folder: folder, hours: hours)
        print(
            "Week soak \(id): \(windows.name), a clone of \(windows.base?.name ?? settings.base), for \(hours) hours; "
                + "OSMates \(tree.version) at \(tree.commit.prefix(8))\(tree.clean ? "" : " with changes"), "
                + "\(settings.build.rawValue) build; folder \(folder.path).")
        do {
            try await run.prepareTheClone()
        } catch {
            // No checkpoint names the clone yet, so no later run would take it.
            environment.remove(windows.name)
            throw error
        }
        var report = Plan.Report(
            run: id, version: tree.version, commit: tree.commit, clean: tree.clean, build: settings.build,
            app: environment.app.path, folder: folder.path, host: HostReads.host(), machine: windows.name,
            base: windows.base?.name ?? settings.base, hours: hours, started: .now)
        report.abandoned = abandoned
        let checkpoint = Plan.Checkpoint(
            report: report, hostSession: hostSession, eventMark: try environment.lastEvent(of: windows.name))
        try run.save(checkpoint)
        return (run, WeekSoak(checkpoint: checkpoint, machine: run, clock: WallClock(), save: { try run.save($0) }))
    }

    static func resume(
        _ checkpoint: Plan.Checkpoint, in folder: URL, environment: IntegrationEnvironment, iso: URL,
        inputs: WindowsBaseManifest.Inputs, restarted: Bool
    ) async throws -> (WeekSoakRun, WeekSoak) {
        let windows = WindowsRun(
            environment: environment, mode: .machine, iso: iso, inputs: inputs, name: checkpoint.report.machine)
        windows.windowless = true
        try await windows.takeTheMachine(cloning: nil)
        let run = WeekSoakRun(
            environment: environment, windows: windows, folder: folder, hours: checkpoint.report.hours)
        print(
            "Week soak \(checkpoint.report.run): resuming on \(windows.name) after tick "
                + "\(checkpoint.tick.map(String.init) ?? "none") of \(Plan.lastTick(hours: run.hours))"
                + (restarted ? "; the Mac restarted, so it starts on a new worker and the run claims no week" : "")
                + ".")
        var checkpoint = checkpoint
        let state = try environment.status(of: try windows.spec)?.state
        if state == nil || state?.isFinal == true {
            try await windows.startsAlone(windows.name, windows.windowOptions + ["--wait", "agent"])
            try await windows.showsTheDesktop()
        }
        if restarted {
            try run.fillsTheGuestsMemory()
            // The start's own events, and osmatesd's on the worker the Mac's restart ended, are not the week's.
            checkpoint.eventMark = try environment.lastEvent(of: windows.name)
        }
        // The test's suite may have registered osmatesd again, as the release soak's resume allows.
        checkpoint.daemon = try environment.daemonProcessIdentifier()
        try run.save(checkpoint)
        return (run, WeekSoak(checkpoint: checkpoint, machine: run, clock: WallClock(), save: { try run.save($0) }))
    }

    static func abandon(
        _ checkpoint: Plan.Checkpoint, in folder: URL, _ reason: ReleaseSoakPlan.Abandon,
        environment: IntegrationEnvironment
    ) -> ReleaseSoakPlan.Abandoned {
        ReleaseSoakRun.abandon(checkpoint, of: "Week soak", in: folder, reason, environment: environment) {
            try writes($0, to: $1)
        }
    }

    func prepareTheClone() async throws {
        try await ReleaseSoakRun.setsUp(windows)
        try FileManager.default.createDirectory(at: shareFolder, withIntermediateDirectories: true)
        try environment.run(
            environment.cli, "vm", "set", name, "--share", "\(Self.share)=\(shareFolder.path(percentEncoded: false))")
        _ = try await environment.eventually(timeout: .seconds(60)) { sharesDrive() != nil }
        _ = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", "$null=New-Item -ItemType Directory -Force \(Self.work)")
        try await windows.showsTheDesktop()
        try fillsTheGuestsMemory()
    }

    // ADR-0149's method: the worker then holds the guest's whole memory, so what grows after is OSMates' own.
    static let fill = """
        $ErrorActionPreference = 'Stop'
        Add-Type -TypeDefinition 'using System; using System.Collections.Generic; using System.Runtime.InteropServices;
        public static class Fill {
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr VirtualAlloc(IntPtr a, UIntPtr s, uint t, uint p);
        [DllImport("kernel32.dll")] static extern bool VirtualFree(IntPtr a, UIntPtr s, uint t);
        public static long Touch(long total) { const long chunk = 256L << 20; long done = 0; var held = new List<IntPtr>();
        try { while (done < total) { long size = Math.Min(chunk, total - done);
        IntPtr p = VirtualAlloc(IntPtr.Zero, (UIntPtr)(ulong)size, 0x3000, 4); if (p == IntPtr.Zero) { break; }
        held.Add(p); for (long o = 0; o < size; o += 4096) { Marshal.WriteByte(p, (int)o, 1); } done += size; } }
        finally { foreach (var p in held) { VirtualFree(p, UIntPtr.Zero, 0x8000); } } return done; } }'
        $free = [long](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB
        $want = [Math]::Max([long]0, $free - 256MB)
        "OSMATES-FILLED $([Fill]::Touch($want)) of $want"
        """

    func fillsTheGuestsMemory() throws {
        let encoded = Data(Self.fill.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }).base64EncodedString()
        let output = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encoded)
        guard let match = output.firstMatch(of: /OSMATES-FILLED (\d+) of (\d+)/), let filled = Int64(match.1),
            let wanted = Int64(match.2), wanted - filled <= 256 << 20
        else {
            throw UnmetNeed(description: "the guest did not write its free memory: \(output.suffix(300))")
        }
        print("Week soak: the guest wrote \(filled >> 20) MiB of its free memory and freed it.")
    }

    func save(_ checkpoint: Plan.Checkpoint) throws {
        try checkpoint.encoded().write(to: folder.appending(path: ReleaseSoakRun.checkpointName), options: .atomic)
    }

    static func writes(_ report: Plan.Report, to folder: URL) throws {
        try report.encoded().write(to: folder.appending(path: "report.json"), options: .atomic)
        try report.junit.xml().write(to: folder.appending(path: "junit.xml"), options: .atomic)
        try Data(report.csv.utf8).write(to: folder.appending(path: "memory.csv"), options: .atomic)
    }

    // OSMATES_KEEP_FAILED_MACHINES=1 keeps a failed run's clone, stopped.
    func finish(_ soak: WeekSoak) throws -> Plan.Report {
        let report = try soak.finish()
        try Self.writes(report, to: folder)
        environment.remove(name)
        let growth = report.growth.map {
            "worker \($0.worker) \($0.bytes >= 0 ? "grew" : "shrank") \(MachineMemory.spoken($0.bytes.magnitude))"
        }
        print(
            "Week soak \(report.run): \(report.result?.rawValue ?? "unknown")\(report.partial == true ? ", partial" : "") "
                + "with \(report.allFindings.count) findings in \(report.samples.count) reads and \(report.rounds.count) "
                + "hours; \(growth ?? "growth not judged"); \(report.counts.overBudget) over the budget, "
                + "\(report.counts.workerRestarts) worker and \(report.counts.guestRestarts) guest restarts, "
                + "\(report.daemonRestarts.unplanned) of osmatesd on its own, \(report.counts.stalls) stalls; "
                + "\(folder.path).")
        return report
    }

    // MARK: - Reads

    func read() async -> Plan.Reading {
        let started = ContinuousClock.now
        let info = try? PublishedJSON.decoder().decode(
            MachineInfo.self,
            from: Data(
                environment.run(
                    environment.cli, "vm", "info", name, "--json", timeout: .seconds(Plan.Bounds.info)
                ).utf8))
        let seconds = info.map { _ in (ContinuousClock.now - started).seconds }
        let id = try? windows.configuration().id
        return Plan.Reading(
            worker: info?.status.workerProcessIdentifier ?? id.flatMap { environment.workers(of: $0).first },
            memory: info?.memory, state: info?.status.state, pauseReason: info?.status.pauseReason,
            daemon: try? environment.daemonProcessIdentifier(),
            seconds: seconds, disk: (try? windows.bundle.rootDisk).flatMap(WindowsLibrary.unsharedBytes(of:)))
    }

    func events(after sequence: UInt64) async -> [VirtualMachineEvent] {
        guard let output = try? environment.run(environment.cli, "vm", "events", name, "--json") else { return [] }
        let decoder = PublishedJSON.decoder()
        return output.split(separator: "\n").compactMap {
            try? decoder.decode(VirtualMachineEvent.self, from: Data($0.utf8))
        }.filter { $0.sequence > sequence }
    }

    func host() -> Plan.HostReading {
        let (_, slept) = ReleaseSoakPlan.slept(
            continuous: ContinuousClock.now - clocks.continuous, suspending: SuspendingClock.now - clocks.suspending)
        clocks = (SuspendingClock.now, ContinuousClock.now)
        return Plan.HostReading(
            free: HostReads.freeBytes(), swapUsed: HostReads.swapUsed(), load: HostReads.load(),
            thermal: HostReads.thermal(), pressure: pressure.level.withLock { $0 }, slept: slept)
    }

    // MARK: - Steps

    func perform(_ step: Plan.Step, round: Int) async throws -> Plan.StepResult {
        let started = SuspendingClock.now
        var result: Plan.StepResult
        switch step {
        case .exec: result = execs()
        case .copy: result = try copies()
        case .share: result = try sharesAFile()
        case .fetch: result = fetches()
        case .resize: result = try await resizes(round: round)
        case .pause: result = try await pausesAndResumes()
        case .daemonRestart: result = try await restartsTheDaemon()
        case .end: result = ends()
        }
        result.seconds = result.seconds ?? (SuspendingClock.now - started).seconds
        return result
    }

    func recovers(after step: Plan.Step) async throws {
        guard step == .pause, try environment.status(of: try windows.spec)?.state == .paused else { return }
        try environment.run(environment.cli, "vm", "resume", name)
        print("Week soak: resumed \(name), which the cut left paused.")
    }

    func answers() -> Bool {
        (try? environment.run(
            environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "ver", timeout: .seconds(Plan.Bounds.exec)))?
            .contains("Microsoft Windows") == true
    }

    func execs() -> Plan.StepResult {
        let started = SuspendingClock.now
        let answered = answers()
        let seconds = (SuspendingClock.now - started).seconds
        return Plan.StepResult(
            .exec, seconds: seconds,
            findings: answered ? [] : [Finding(.stall, "the agent did not answer cmd /c ver within 60 s")],
            answered: answered)
    }

    static func randomFile(at url: URL, bytes count: Int) throws -> String {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { bytes in
            var generator = SystemRandomNumberGenerator()
            for index in stride(from: 0, to: bytes.count, by: 8) {
                bytes.storeBytes(of: generator.next(), toByteOffset: index, as: UInt64.self)
            }
        }
        try data.write(to: url)
        return sha256(data)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func guestHash(_ path: String) -> String? {
        try? environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-FileHash '\(path)' -Algorithm SHA256).Hash.ToLower()")
    }

    // 16 MiB into the guest and back through the agent, hash-checked on both sides.
    func copies() throws -> Plan.StepResult {
        let local = folder.appending(path: "copy", directoryHint: .isDirectory)
        let back = local.appending(path: "back", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        let digest = try Self.randomFile(at: local.appending(path: "copy.bin"), bytes: Plan.copyBytes)
        let guestFile = "\(Self.work)\\copy.bin"
        defer { _ = try? environment.exec(name, ["cmd.exe", "/c", "del /q \(guestFile)"]) }
        if let failure = environment.failure([
            "vm", "copy", local.appending(path: "copy.bin").path, "\(name):\(Self.work)\\",
        ]) {
            return Plan.StepResult(
                .copy, findings: [Finding(.copy, "vm copy into the guest failed: \(failure.prefix(200))")])
        }
        var findings: [Finding] = []
        let inGuest = guestHash(guestFile)
        if inGuest != digest {
            findings.append(Finding(.copy, "the guest's copy hashes \(inGuest ?? "unread"), not \(digest)"))
        }
        if let failure = environment.failure(["vm", "copy", "\(name):\(guestFile)", back.path]) {
            findings.append(Finding(.copy, "vm copy out of the guest failed: \(failure.prefix(200))"))
        } else {
            let returned = (try? Data(contentsOf: back.appending(path: "copy.bin"))).map(Self.sha256)
            if returned != digest {
                findings.append(Finding(.copy, "the copy came back hashing \(returned ?? "unread"), not \(digest)"))
            }
        }
        return Plan.StepResult(.copy, findings: findings)
    }

    func sharesDrive() -> String? {
        (try? environment.run(environment.cli, "vm", "info", name))?.firstMatch(of: /under ([A-Z]:\\) in the guest/)
            .map { String($0.1) }
    }

    // viofs's known failed read is tried again, as the Windows suite's share reads are (virtio-win #1659).
    func readsTheShare(_ command: String, notes: inout [String]) -> String? {
        for attempt in 1...3 {
            do {
                return try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", command)
            } catch let failure as CommandFailure where failure.output.contains("Error performing inpage operation") {
                notes.append("the share's read \(attempt) hit viofs's failed inpage operation")
            } catch {
                return nil
            }
        }
        return nil
    }

    // 16 MiB from the Mac through the share, read in the guest, copied beside itself there and read back on the Mac.
    func sharesAFile() throws -> Plan.StepResult {
        let (sent, returned) = (
            shareFolder.appending(path: "to-guest.bin"), shareFolder.appending(path: "from-guest.bin")
        )
        defer {
            try? FileManager.default.removeItem(at: sent)
            try? FileManager.default.removeItem(at: returned)
        }
        let digest = try Self.randomFile(at: sent, bytes: Plan.copyBytes)
        guard let drive = sharesDrive() else {
            return Plan.StepResult(.share, findings: [Finding(.share, "vm info names no drive for the shares")])
        }
        let root = "\(drive)\(Self.share)"
        var (findings, notes): ([Finding], [String]) = ([], [])
        let read = readsTheShare(
            "(Get-FileHash '\(root)\\to-guest.bin' -Algorithm SHA256).Hash.ToLower()", notes: &notes)
        if read != digest {
            findings.append(Finding(.share, "the guest reads the share's file as \(read ?? "nothing"), not \(digest)"))
        }
        _ = readsTheShare("Copy-Item '\(root)\\to-guest.bin' '\(root)\\from-guest.bin'; 'copied'", notes: &notes)
        let back = (try? Data(contentsOf: returned)).map(Self.sha256)
        if back != digest {
            findings.append(Finding(.share, "the guest's copy in the share hashes \(back ?? "unread") on the Mac"))
        }
        return Plan.StepResult(.share, findings: findings, notes: notes)
    }

    // 16 MiB from a server the run opens on the gateway's address, as the release soak fetches it.
    func fetches() -> Plan.StepResult {
        let gateway =
            (try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", ReleaseSoakRun.gateway))
            ?? ""
        guard !gateway.isEmpty else {
            return Plan.StepResult(.fetch, findings: [Finding(.network, "the guest names no default gateway")])
        }
        let server: ByteServer
        do {
            server = try ByteServer(size: Plan.fetchBytes, address: gateway)
        } catch {
            return Plan.StepResult(
                .fetch, findings: [Finding(.network, "no server on the gateway \(gateway): \(error)")])
        }
        defer { server.stop() }
        let fetched = try? environment.guestOutput(
            name, "curl.exe", "-s", "-o", "NUL", "--max-time", "120", "-w", "%{size_download}",
            "http://\(gateway):\(server.port)/")
        guard fetched.flatMap({ Int($0) }) == Plan.fetchBytes else {
            return Plan.StepResult(
                .fetch,
                findings: [
                    Finding(.network, "fetched \(fetched ?? "nothing") of \(Plan.fetchBytes) bytes from the gateway")
                ])
        }
        return Plan.StepResult(.fetch)
    }

    func screenshotSize() -> Plan.DisplaySize? {
        let file = folder.appending(path: "screen.png")
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? environment.run(environment.cli, "vm", "screenshot", name, "--output", file.path)) != nil,
            let image = CGImageSourceCreateWithURL(file as CFURL, nil).flatMap({
                CGImageSourceCreateImageAtIndex($0, 0, nil)
            })
        else { return nil }
        return Plan.DisplaySize(image.width, image.height)
    }

    // The other of the two sizes, on the user's desktop, which Windows locks or leaves for the login screen at times.
    func resizes(round: Int) async throws -> Plan.StepResult {
        let size = Plan.displaySize(round: round)
        var notes: [String] = []
        _ = try? environment.run(environment.cli, "vm", "key", name, "shift")
        if (try? environment.run(environment.cli, "vm", "info", name))?.contains("Screen: the login screen shows")
            == true
        {
            do {
                try await windows.showsTheDesktop()
                notes.append("signed in again at the login screen")
            } catch {
                return Plan.StepResult(.resize, findings: [Finding(.signIn, "\(error)")], notes: notes)
            }
        }
        if let failure = environment.failure(["vm", "resize", name, size.description]) {
            return Plan.StepResult(
                .resize, findings: [Finding(.display, "vm resize \(size) failed: \(failure.prefix(200))")], notes: notes
            )
        }
        var shown: Plan.DisplaySize?
        let changed = try await environment.eventually(timeout: .seconds(Plan.Bounds.resize)) {
            shown = screenshotSize()
            return shown == size
        }
        let findings =
            changed ? [] : [Finding(.display, "the display shows \(shown.map { "\($0)" } ?? "nothing"), not \(size)")]
        return Plan.StepResult(.resize, findings: findings, notes: notes)
    }

    // 30 s held, then the agent answers within a minute and the guest's clock is the Mac's again (ADR-0048).
    func pausesAndResumes() async throws -> Plan.StepResult {
        let start = Date.now
        if let failure = environment.failure(["vm", "pause", name]) {
            return Plan.StepResult(.pause, findings: [Finding(.pause, "vm pause failed: \(failure.prefix(200))")])
        }
        try await Task.sleep(for: .seconds(Plan.Bounds.pause), clock: .suspending)
        if let failure = environment.failure(["vm", "resume", name]) {
            throw WeekSoak.Ended(check: .pause, description: "vm resume failed: \(failure.prefix(200))")
        }
        var findings: [Finding] = []
        let answered = try await environment.eventually(timeout: .seconds(Plan.Bounds.resume), every: .seconds(2)) {
            answers()
        }
        if !answered {
            findings.append(Finding(.pause, "the agent did not answer within 60 s of the resume"))
        }
        let end = Date.now
        var offset: Finding?
        let set = try await environment.eventually(timeout: .seconds(30), every: .seconds(5)) {
            let sent = Date.now
            guard
                let text = try? environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()"),
                let milliseconds = Int64(text)
            else { return false }
            offset = ReleaseSoakPlan.judgeClock(
                guest: ReleaseSoakPlan.date(milliseconds: milliseconds), sent: sent, received: .now, elapsed: 0)
            return offset == nil
        }
        if !set {
            findings.append(offset ?? Finding(.clock, "the guest's clock was not read after the resume"))
        }
        return Plan.StepResult(
            .pause, findings: findings,
            paused: DateInterval(start: start, end: end.addingTimeInterval(Plan.Bounds.resume)))
    }

    // osmatesd ends and launchd starts it again; the worker rejoins it and the agent answers within a minute (ADR-0010).
    func restartsTheDaemon() async throws -> Plan.StepResult {
        let id = try windows.configuration().id
        let worker = environment.workers(of: id).first
        do {
            try environment.killDaemon()
        } catch {
            return Plan.StepResult(.daemonRestart, findings: [Finding(.daemon, "osmatesd's restart failed: \(error)")])
        }
        var findings: [Finding] = []
        let daemon = try? environment.daemonProcessIdentifier()
        if environment.workers(of: id).first != worker {
            findings.append(
                Finding(.daemon, "osmatesd's restart changed the worker from \(worker.map(String.init) ?? "none")"))
        }
        let answered = try await environment.eventually(
            timeout: .seconds(Plan.Bounds.daemonRestart), every: .seconds(2)
        ) {
            answers()
        }
        if !answered {
            findings.append(Finding(.daemon, "the agent did not answer within 60 s of osmatesd's restart"))
        }
        return Plan.StepResult(
            .daemonRestart, findings: findings, notes: ["osmatesd restarted on purpose"], daemon: daemon)
    }

    // The clone's diagnostics archive, kept with the run.
    func ends() -> Plan.StepResult {
        let diagnostics = folder.appending(path: "diagnostics", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: diagnostics, withIntermediateDirectories: true)
        guard
            let failure = environment.failure([
                "diagnostics", name, "--last", "\(min(168, max(1, hours)))h", "--output", diagnostics.path,
            ])
        else { return Plan.StepResult(.end) }
        return Plan.StepResult(
            .end, findings: [Finding(.end, "osmates diagnostics did not write its archive: \(failure.prefix(300))")])
    }
}

// The week's ticks keep to the Mac's wall clock, which goes on while it sleeps, as the machine's time does.
final class WallClock: WeekSoakClock {
    var now: Date { .now }

    func sleep(until date: Date) async throws {
        let seconds = date.timeIntervalSinceNow
        if seconds > 0 {
            try await Task.sleep(for: .seconds(seconds), clock: .continuous)
        }
    }
}
