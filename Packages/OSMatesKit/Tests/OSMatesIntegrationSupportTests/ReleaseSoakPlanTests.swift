import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesIntegrationSupport
import Testing

// The release soak's plan, judgements, checkpoint and record, apart from any machine (ADR-0118).
struct ReleaseSoakPlanTests {
    typealias Plan = ReleaseSoakPlan
    typealias Probe = ReleaseSoakPlan.Probe

    @Test func ordersThePhases() throws {
        #expect(
            Plan.phases.map { "\($0.id) \($0.count)" } == [
                "restarts-1 50", "cold-boots-1 10", "feature-update 1", "restarts-2 50", "cumulative-update 1",
                "cold-boots-2 10", "displays 1", "end 1",
            ])
        #expect(Plan.phases.filter { $0.kind == .restarts }.reduce(0) { $0 + $1.count } == 100)
        #expect(Plan.phases.filter { $0.kind == .coldBoots }.reduce(0) { $0 + $1.count } == 20)
        #expect(!Plan.isPartial(try Plan.select(nil)))
        #expect(!Plan.isPartial(try Plan.select("")))
    }

    @Test func selectsPhases() throws {
        let selected = try Plan.select("cold-boots-1:2,restarts-1:3")
        #expect(selected.map { "\($0.id) \($0.count)" } == ["restarts-1 3", "cold-boots-1 2"])
        #expect(Plan.isPartial(selected))
        #expect(try Plan.select("feature-update").map(\.id) == ["feature-update"])

        #expect(throws: Plan.SelectionError.unknownPhase("reboots")) { try Plan.select("restarts-1,reboots:2") }
        let unknown = Plan.SelectionError.unknownPhase("reboots").description
        for phase in Plan.phases {
            #expect(unknown.contains(phase.id), "\(unknown)")
        }
        #expect(throws: Plan.SelectionError.tooMany("restarts-1", asked: 51, most: 50)) {
            try Plan.select("restarts-1:51")
        }
        #expect(throws: Plan.SelectionError.notACount("restarts-1:0")) { try Plan.select("restarts-1:0") }
    }

    @Test func signsInOnSchedule() {
        for phase in Plan.phases where phase.kind == .restarts {
            #expect((1...phase.count).filter { Plan.signsIn(kind: .restarts, index: $0) } == [10, 20, 30, 40, 50])
        }
        for phase in Plan.phases where phase.kind == .coldBoots {
            #expect((1...phase.count).filter { Plan.signsIn(kind: .coldBoots, index: $0) } == [5, 10])
        }
        #expect(!Plan.signsIn(kind: .featureUpdate, index: 10))
        #expect(!Plan.signsIn(kind: .displays, index: 1))
    }

    @Test func plansDaemonRestarts() {
        var done: [String] = []
        for phase in Plan.phases {
            for cycle in 1...phase.count where Plan.restartsTheDaemon(phase: phase.id, cycle: cycle, done: done) {
                done.append(Plan.daemonRestartKey(phase: phase.id))
                #expect(cycle == (phase.kind == .restarts ? 25 : 5), "\(phase.id) #\(cycle)")
            }
        }
        #expect(done == ["restarts-1#25", "cold-boots-1#5", "restarts-2#25", "cold-boots-2#5"])
        // A cycle redone after a resume restarts osmatesd no second time, and a later one makes up for none.
        #expect(!Plan.restartsTheDaemon(phase: "restarts-1", cycle: 25, done: ["restarts-1#25"]))
        #expect(!Plan.restartsTheDaemon(phase: "restarts-1", cycle: 26, done: []))
    }

    static let host = Plan.Host(
        chip: "Apple M4 Pro", model: "Mac16,11", cores: 12, memory: 24 << 30, macOS: "27.0.1 (26A434)",
        name: "Someones-Mac-mini", user: "someone")

    static func report(selection: [Plan.Phase] = Plan.phases, commit: String = "abc1234") -> Plan.Report {
        Plan.Report(
            run: "a1b2c3", version: "0.2.0", commit: commit, clean: true, build: .release,
            app: "/Users/someone/osmates/.build/xcode/Build/Products/Release/OSMates.app",
            folder: "/Users/someone/osmates/.build/soak/a1b2c3", host: host, machine: "it-soak-a1b2c3",
            base: "winbase-dd8add0", iso: WindowsBaseManifest.Media(name: "win11-26300.iso", sha256: "ab12"),
            selection: selection, started: Date(timeIntervalSince1970: 1_800_000_000))
    }

    static let session = "56F1CB72-2D0B-4C35-9F43-6F1C8A2B9E10"

    static func checkpoint(at position: Plan.Position, update: Plan.UpdateStep? = nil) -> Plan.Checkpoint {
        var checkpoint = Plan.Checkpoint(report: report(), hostSession: session)
        checkpoint.position = position
        checkpoint.update = update
        return checkpoint
    }

    static func asked(_ edit: (inout Plan.Request) -> Void = { _ in }) -> Plan.Request {
        let report = report()
        var asked = Plan.Request(
            commit: report.commit, clean: true, selection: report.selection, build: report.build, app: report.app,
            iso: report.iso)
        edit(&asked)
        return asked
    }

    static func resumption(
        of checkpoint: Plan.Checkpoint, asked: Plan.Request = asked(), session: String = session,
        clone: Plan.Clone = .kept, panics: [String] = []
    ) -> Plan.Resumption {
        Plan.resumption(of: checkpoint, asked: asked, hostSession: session, clone: clone, panics: panics)
    }

    @Test func resumesWhereItStopped() {
        let after17 = Self.checkpoint(at: Plan.Position(phase: 0, cycle: 17, done: true))
        #expect(Self.resumption(of: after17) == .continue(phase: 0, cycle: 18, redo: false, update: nil))
        let during18 = Self.checkpoint(at: Plan.Position(phase: 0, cycle: 18, done: false))
        #expect(Self.resumption(of: during18) == .continue(phase: 0, cycle: 18, redo: true, update: nil))
        let lastRestart = Self.checkpoint(at: Plan.Position(phase: 0, cycle: 50, done: true))
        #expect(Self.resumption(of: lastRestart) == .continue(phase: 1, cycle: 1, redo: false, update: nil))
        let upgrading = Self.checkpoint(at: Plan.Position(phase: 2, cycle: 1, done: false), update: .started)
        #expect(Self.resumption(of: upgrading) == .continue(phase: 2, cycle: 1, redo: true, update: .started))

        #expect(
            Self.resumption(of: during18, asked: Self.asked { $0.commit = "def5678" })
                == .abandon(.otherCommit("abc1234")))
        let panics = ["Kernel-2026-10-30-031207.panic"]
        #expect(
            Self.resumption(of: during18, session: "0D7E40A1-8C1B-4F0E-A7A9-2B6C1E3F5D77", panics: panics)
                == .abandon(.hostRestarted(panics: panics)))
        #expect(Plan.Abandon.hostRestarted(panics: panics).description.contains(panics[0]))
        #expect(Plan.Abandon.hostRestarted(panics: []).description == "the Mac restarted")

        var finished = during18
        finished.finished = true
        #expect(Self.resumption(of: finished, asked: Self.asked { $0.commit = "def5678" }, clone: .gone) == .finished)
    }

    // A cut run goes on only for the same phases, build, app and ISO, and with its clone and base still there.
    @Test func abandonsARunAskedForAnotherSoak() throws {
        let during18 = Self.checkpoint(at: Plan.Position(phase: 0, cycle: 18, done: false))
        let short = try Plan.select("restarts-1:3,cold-boots-1:2")
        let installed = "/Applications/OSMates.app"
        let other = WindowsBaseManifest.Media(name: "win11-26400.iso", sha256: "cd34")
        for (asked, words) in [
            (Self.asked { $0.selection = short }, "asks for restarts-1:3,cold-boots-1:2"),
            (Self.asked { $0.build = .installed }, "asks for the installed build"),
            (Self.asked { $0.app = installed }, "at \(installed)"),
            (Self.asked { $0.iso = other }, "gives win11-26400.iso"),
        ] {
            guard case .abandon(.otherRequest(let difference)) = Self.resumption(of: during18, asked: asked) else {
                Issue.record("\(asked) went on")
                continue
            }
            #expect(difference.contains(words), "\(difference)")
        }
        var cut = during18
        cut.report.selection = short
        guard case .abandon(.otherRequest(let full)) = Self.resumption(of: cut) else {
            Issue.record("a cut short run went on as the full soak")
            return
        }
        #expect(full.contains("asks for every phase"), "\(full)")

        #expect(
            Self.resumption(of: during18, clone: .gone)
                == .abandon(.cloneGone("it-soak-a1b2c3 is gone from the library")))
        #expect(
            Self.resumption(of: during18, clone: .baseGone("winbase-dd8add0"))
                == .abandon(.cloneGone("it-soak-a1b2c3's base winbase-dd8add0 is gone")))
    }

    // Changes in the code at any start make the run's record dirty.
    @Test func keepsATreeDirtyOnceItWas() {
        let during18 = Self.checkpoint(at: Plan.Position(phase: 0, cycle: 18, done: false))
        #expect(
            Self.resumption(of: during18, asked: Self.asked { $0.clean = false })
                == .continue(phase: 0, cycle: 18, redo: true, update: nil))
        #expect(!Plan.resumed(during18, asked: Self.asked { $0.clean = false }).report.clean)
        #expect(Plan.resumed(during18, asked: Self.asked()).report.clean)
        var dirty = during18
        dirty.report.clean = false
        #expect(!Plan.resumed(dirty, asked: Self.asked()).report.clean)
    }

    static let activation = Plan.Activation(
        path: "/Users/someone/Downloads/osmates-offline-0123456789ab.jwt",
        sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08")

    @Test(.timeLimit(.minutes(1))) func importsTheActivationOnceBeforeTheFirstStart() {
        let withFile = Self.asked { $0.activation = Self.activation }
        #expect(Plan.opening(withFile) == [.importsTheActivation(Self.activation), .clonesTheBase, .startsTheClone])
        #expect(Plan.opening(Self.asked()) == [.clonesTheBase, .startsTheClone])

        // Another file, or none, is another request, so a new run imports its own.
        func difference(_ cut: Plan.Checkpoint, _ asked: Plan.Request) -> String? {
            guard case .abandon(.otherRequest(let difference)) = Self.resumption(of: cut, asked: asked) else {
                return nil
            }
            return difference
        }
        let file = "osmates-offline-0123456789ab.jwt 9f86d081884c"
        for position in [
            Plan.Position(phase: 0, cycle: 0, done: true), Plan.Position(phase: 0, cycle: 18, done: false),
            Plan.Position(phase: 2, cycle: 1, done: false),
        ] {
            var cut = Self.checkpoint(at: position)
            cut.report.activation = Self.activation
            guard case .continue = Self.resumption(of: cut, asked: withFile) else {
                Issue.record("a cut run with its file at \(position) did not go on")
                continue
            }
            #expect(difference(cut, Self.asked()) == "the run imported \(file), and this make soak gives none")
        }
        let renewed = Plan.Activation(path: "/Users/someone/Downloads/osmates-offline-ba9876543210.jwt", sha256: "cd34")
        var cut = Self.checkpoint(at: Plan.Position(phase: 0, cycle: 18, done: false))
        cut.report.activation = Self.activation
        #expect(
            difference(cut, Self.asked { $0.activation = renewed })
                == "the run imported \(file), and this make soak gives osmates-offline-ba9876543210.jwt cd34")
        let earlier = Self.checkpoint(at: Plan.Position(phase: 0, cycle: 18, done: false))
        #expect(
            difference(earlier, withFile) == "the run imported no activation file, and this make soak gives \(file)")
    }

    @Test(.timeLimit(.minutes(1))) func takesProOnlyFromAnActivationFile() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pro = Entitlement(
            edition: .pro, basis: .account, features: Set(EditionFeature.allCases.filter { $0.edition == .pro }),
            validThrough: now.addingTimeInterval(300 * 86_400))
        let signedOut = AccountStatus(availability: .signedOut, machineID: String(repeating: "ab", count: 32))
        #expect(Plan.judgeActivation(signedOut, pro, at: now) == nil)

        var signedIn = signedOut
        signedIn.availability = .signedIn
        #expect(Plan.judgeActivation(signedIn, pro, at: now) == "this Mac is signed in to its account")
        #expect(Plan.judgeActivation(.notInThisBuild, pro, at: now) == "the app has no account")
        let free = Entitlement(edition: .free, basis: .account, features: [])
        #expect(Plan.judgeActivation(signedOut, free, at: now) == "osmatesd decides free (account)")
        var lapsed = free
        lapsed.lapse = .ended(on: now)
        #expect(
            Plan.judgeActivation(signedOut, lapsed, at: now)?.hasPrefix("osmatesd decides free (account): ") == true)
        var unbounded = pro
        unbounded.validThrough = nil
        #expect(Plan.judgeActivation(signedOut, unbounded, at: now) != nil, "an activation file runs out")
        let team = Entitlement(
            edition: .team, basis: .account, features: Set(EditionFeature.allCases),
            validThrough: now.addingTimeInterval(30 * 86_400))
        #expect(Plan.judgeActivation(signedOut, team, at: now) != nil)
        #expect(Plan.judgeActivation(signedOut, Entitlement(edition: .pro, basis: .beta, features: []), at: now) != nil)
    }

    @Test(.timeLimit(.minutes(1))) func namesTheActivationFileInTheReportAndRecord() throws {
        let report = Self.passed { $0.activation = Self.activation }
        #expect(report.activation == Self.activation)
        let record = Plan.Record(report: report)
        #expect(record.activation?.path == "~/Downloads/osmates-offline-<machine>.jwt")
        #expect(record.activation?.sha256 == Self.activation.sha256)
        #expect(record.isRecordable(version: "0.2.0"))
        let text = String(decoding: try record.encoded(), as: UTF8.self)
        #expect(
            !text.contains("/Users/") && !text.localizedCaseInsensitiveContains("someone")
                && !text.contains("0123456789ab"), "\(text)")
        #expect(try Plan.decoder.decode(Plan.Record.self, from: record.encoded()) == record)
        #expect(Plan.Record(report: Self.passed()).activation == nil)
    }

    @Test func judgesTheConsole() {
        let console = """
            BdsDxe: loading Boot0001 "Windows Boot Manager" from HD(1,GPT,...)
            BdsDxe: starting Boot0001 "Windows Boot Manager" from HD(1,GPT,...)
            BdsDxe: starting Boot0080 "Windows Setup" from PciRoot(0x0)
            BdsDxe: starting Boot0001 "Windows Boot Manager" from HD(1,GPT,...)
            """
        #expect(Plan.bootManagerLines(in: console) == 2)
        #expect(Plan.bootManagerStarted(kind: .restarts, before: 3, after: 4))
        #expect(!Plan.bootManagerStarted(kind: .restarts, before: 3, after: 3))
        #expect(Plan.bootManagerStarted(kind: .coldBoots, before: 7, after: 1))
        #expect(!Plan.bootManagerStarted(kind: .coldBoots, before: 7, after: 0))
    }

    @Test func judgesTheWorker() {
        #expect(Plan.judgeWorker(kind: .restarts, before: 100, after: 100) == nil)
        #expect(Plan.judgeWorker(kind: .restarts, before: 100, after: 200)?.check == .worker)
        #expect(Plan.judgeWorker(kind: .coldBoots, before: 100, after: 100)?.check == .worker)
        #expect(Plan.judgeWorker(kind: .coldBoots, before: 100, after: 200) == nil)
        #expect(Plan.judgeWorker(kind: .coldBoots, before: 100, after: nil)?.check == .worker)
    }

    // OSMates records a Windows restart once its read of the last frame lands, or that read's wait after the restart.
    @Test func waitsOutTheRunnersReadOfTheLastFrame() {
        #expect(Plan.Bounds.restartedEvent >= VirtualMachineRunner.Timing().restartReadWait * 2)
    }

    // Once a worker: later cycles say nothing more, also after one without a reading (ADR-0149 point 7).
    @Test func judgesMemory() throws {
        let spec = VirtualMachineSpec(
            name: "it-soak", cpuCount: 4, memorySize: Plan.guestMemory,
            boot: .firmware(FirmwareBoot(code: URL(filePath: "/code.fd"), variables: URL(filePath: "/vars.fd"))))
        let budget = MemoryBudget(for: spec)
        func memory(peak: UInt64) -> MachineMemory {
            MachineMemory(footprint: Plan.guestMemory + (300 << 20), peak: peak, budget: budget, isOverBudget: false)
        }
        func read(_ worker: Int32, peak: UInt64) -> Plan.Cycle {
            Self.read("restarts-1", 1, worker: worker, footprint: Plan.guestMemory + (300 << 20), peak: peak)
        }
        let within = memory(peak: budget.bytes)
        let above = memory(peak: budget.bytes + 1)
        #expect(Plan.judgeMemory(within, worker: 100, after: []) == nil)
        let finding = try #require(Plan.judgeMemory(above, worker: 100, after: []))
        #expect(finding.check == .memory)
        #expect(finding.detail.contains("passed its \(MachineMemory.spoken(budget.bytes)) budget"), "\(finding)")
        let failed = read(100, peak: budget.bytes + 1)
        let unread = Self.cycle("feature-update", 1, agent: 30)
        #expect(Plan.judgeMemory(above, worker: 100, after: [failed]) == nil)
        #expect(Plan.judgeMemory(above, worker: 100, after: [failed, unread]) == nil, "the update read nothing")
        #expect(Plan.judgeMemory(above, worker: 100, after: [read(100, peak: budget.bytes)])?.check == .memory)
        #expect(Plan.judgeMemory(above, worker: 200, after: [failed])?.check == .memory, "a new worker")
        #expect(Plan.judgeMemory(above, worker: nil, after: [failed])?.check == .memory)
        #expect(Plan.judgeMemory(nil, worker: 100, after: [failed]) == nil)
    }

    static func group(
        _ provider: String, _ id: Int, level: Int, log: String = "System", message: String = "",
        properties: [String] = []
    ) -> Probe.EventGroup {
        Probe.EventGroup(log: log, provider: provider, id: id, level: level, message: message, properties: properties)
    }

    @Test func judgesAHardEvent() {
        let crash = Plan.judgeEvents(
            [Self.group("Microsoft-Windows-Kernel-Power", 41, level: 1, properties: ["226", "0", "0"])],
            during: .restarts)
        #expect(crash.findings.map(\.check) == [.events, .bugcheck])
        #expect(crash.findings.last?.detail.contains("0xE2") == true, "\(crash.findings)")

        let dirty = Plan.judgeEvents([Self.group("EventLog", 6008, level: 2)], during: .restarts)
        #expect(dirty.findings.map(\.check) == [.events])

        for warning in [
            Self.group("stornvme", 129, level: 3, message: "Reset to device, \\Device\\RaidPort0, was issued."),
            Self.group("Display", 4101, level: 3), Self.group("Microsoft-Windows-WHEA-Logger", 17, level: 3),
        ] {
            #expect(Plan.judgeEvents([warning], during: .coldBoots).findings.map(\.check) == [.events], "\(warning)")
            #expect(Plan.judgeEvents([warning], during: .featureUpdate).findings.map(\.check) == [.events])
        }
        let report = Plan.judgeEvents(
            [
                Self.group(
                    "Microsoft-Windows-WER-SystemErrorReporting", 1001, level: 2, properties: ["0x000000e2 (0, 0)"])
            ],
            during: .cumulativeUpdate)
        #expect(
            report.findings.contains(Plan.Finding(.bugcheck, "0xE2 in Microsoft-Windows-WER-SystemErrorReporting 1001"))
        )
    }

    @Test func judgesServiceStops() {
        let ours = [
            Self.group("Service Control Manager", 7031, level: 2, properties: ["OSMates Agent", "1"]),
            Self.group("Service Control Manager", 7034, level: 2, properties: ["VirtioFsSvc", "1"]),
        ]
        #expect(Plan.judgeEvents(ours, during: .featureUpdate).findings.count == 2)

        let other = [Self.group("Service Control Manager", 7031, level: 2, properties: ["Print Spooler", "1"])]
        #expect(Plan.judgeEvents(other, during: .restarts).findings.map(\.check) == [.events])
        let known = [
            Plan.KnownError(
                provider: "Service Control Manager", id: 7031, subjects: [.named("Print Spooler")], reason: "a page")
        ]
        let passed = Plan.judgeEvents(other, during: .restarts, known: known)
        #expect(passed.findings.isEmpty && passed.known.count == 1, "\(passed)")
        let elsewhere = [
            Plan.KnownError(provider: "Service Control Manager", id: 7031, subjects: [.named("Spooler")], reason: "x")
        ]
        #expect(Plan.judgeEvents(other, during: .restarts, known: elsewhere).findings.count == 1)
    }

    // What the base's clone logs at every start with the engine idle: C:'s clear key reads 0x2000000, then 0.
    @Test func knowsBitLockersStartReport() {
        let start = ["33554432", "0"].map {
            Self.group(
                "Microsoft-Windows-BitLocker-Driver", 24641, level: 2,
                message: "An unexpected error was encountered attempting to retrieve the BitLocker volume master key "
                    + "during restart.", properties: [$0, "C:", "0"])
        }
        for kind in [Plan.Kind.restarts, .coldBoots] {
            let judged = Plan.judgeEvents(start, during: kind)
            #expect(judged.findings.isEmpty && judged.known.count == 2, "\(judged)")
        }
        // A TPM protector's report, PCRs 7 and 11, and any other code are not the clone's.
        for code in ["33556608", "3221225473"] {
            let other = Self.group("Microsoft-Windows-BitLocker-Driver", 24641, level: 2, properties: [code, "C:"])
            #expect(Plan.judgeEvents([other], during: .restarts).findings.map(\.check) == [.events], "\(code)")
        }
        let elsewhere = Self.group("Microsoft-Windows-BitLocker-Driver", 24620, level: 2, properties: ["0", "C:"])
        #expect(Plan.judgeEvents([elsewhere], during: .restarts).findings.count == 1)
    }

    // TPM-WMI 1041 carries the names of the pre-attestation checks that failed, as the probe reads its JSON.
    @Test func knowsTheMissingEndorsementKeyCertificateAlone() {
        let failed = Self.group(
            "Microsoft-Windows-TPM-WMI", 1040, level: 2,
            message: "Pre-attestation health checks confirm a critical component has failed",
            properties: ["C:\\WINDOWS\\Logs\\MeasuredBoot\\0000000005-0000000000.json"])
        func details(_ checks: String) -> Probe.EventGroup {
            Self.group("Microsoft-Windows-TPM-WMI", 1041, level: 4, properties: [checks])
        }
        let known = Plan.judgeEvents([failed, details("EkCertIsAvailable")], during: .restarts)
        #expect(known.findings.isEmpty && known.known.count == 1, "\(known)")
        #expect(known.known.first?.contains("endorsement key certificate") == true)
        #expect(
            Plan.judgeEvents([details("EkCertIsAvailable"), failed, details("EkCertIsAvailable")], during: .coldBoots)
                .findings.isEmpty)

        let mismatch = Plan.judgeEvents([failed, details("EkCertIsAvailable,PcrsMatchTcgLog")], during: .restarts)
        #expect(mismatch.findings.map(\.check) == [.events])
        #expect(
            mismatch.findings.first?.detail.hasSuffix("; TPM-WMI 1041 says EkCertIsAvailable,PcrsMatchTcgLog") == true,
            "\(mismatch.findings)")
        let oneBootOff = Plan.judgeEvents(
            [failed, details("EkCertIsAvailable"), details("TcgLogFound,EkCertIsAvailable")], during: .restarts)
        #expect(oneBootOff.findings.count == 1)
        let unsaid = Plan.judgeEvents([failed], during: .restarts)
        #expect(unsaid.findings.first?.detail.hasSuffix("; no TPM-WMI 1041") == true, "\(unsaid.findings)")
        #expect(Plan.judgeEvents([details("EkCertIsAvailable,PcrsMatchTcgLog")], during: .restarts).findings.isEmpty)
        #expect(Plan.witnessKeys == ["system|tpm-wmi|1041"])
    }

    @Test func knowsMicrosoftServersAtASessionsEnd() {
        func timeout(_ server: String) -> Probe.EventGroup {
            Self.group(
                "Microsoft-Windows-DistributedCOM", 10010, level: 2,
                message: "The server \(server) did not register with DCOM within the required timeout.",
                properties: [server])
        }
        let servers = [
            "{1A1F4206-0688-4E7F-BE03-D82EC69DF9A5}", "{a463fcb9-6b1c-4e0d-a80b-a2ca7999e25d}",
            "{FD06603A-2BDF-4BB1-B7DF-5DC68F353601}",
            "Microsoft.YourPhone_0.26062.148.0_arm64__8wekyb3d8bbwe!App.AppXq4pp6n5npdnsvfemhypj6kgvembsaa3q.mca",
            "Microsoft.AAD.BrokerPlugin_1000.19580.1000.2_neutral_neutral_cw5n1h2txyewy!Windows.Security.Authentication",
            "MicrosoftWindows.Client.CBS_1000.26100.411.0_arm64__cw5n1h2txyewy!WebExperienceHost.AppX9rnfkj9q8kfv11br",
            "Microsoft.WindowsStore_22610.1401.10.0_arm64__8wekyb3d8bbwe!App.AppXbe",
        ]
        for kind in [Plan.Kind.restarts, .coldBoots] {
            let known = Plan.judgeEvents(servers.map(timeout), during: kind, endedASession: true)
            #expect(known.findings.isEmpty && known.known.count == servers.count, "\(known)")
            // The same servers at a boot that ended no session.
            let unended = Plan.judgeEvents(servers.map(timeout), during: kind)
            #expect(unended.findings.count == servers.count, "\(unended)")
            #expect(unended.findings.allSatisfy { $0.detail.hasSuffix("; the cycle ended no signed-in session") })
        }

        // Another publisher's package, a class by name and a GUID not exactly in braces stay findings.
        for other in [
            "Contoso.Tool_1.0.0.0_arm64__abcdefghjkmnp!App.AppXabc.mca",
            "Microsoft.YourPhone_0.26062.148.0_arm64__abcdefghjkmnp!App.AppXq4pp6n5npdnsvfemhypj6kgvembsaa3q.mca",
            "Microsoft.YourPhone_8wekyb3d8bbwe", "Windows.Gaming.GameBar.PresenceServer.Internal.PresenceWriter",
            "1A1F4206-0688-4E7F-BE03-D82EC69DF9A5", "{1A1F4206-0688-4E7F-BE03-D82EC69DF9A5}x",
        ] {
            let judged = Plan.judgeEvents([timeout(other)], during: .restarts, endedASession: true)
            #expect(judged.findings.count == 1, "\(other)")
            #expect(judged.findings.first?.detail.hasSuffix("session") == false, "\(other)")
        }

        let events = Probe.Events(
            system: Probe.LogRange(oldest: 400, newest: 900, from: 850),
            application: Probe.LogRange(oldest: 1, newest: 300, from: 300), groups: [timeout(servers[0])], cut: false)
        var ended = Self.expectation()
        ended.endedASession = true
        #expect(Plan.judge(Self.probe(events: events), against: ended).findings.isEmpty)
        #expect(Plan.judge(Self.probe(events: events), against: Self.expectation()).findings.map(\.check) == [.events])
    }

    @Test func knowsWindowsUpdateCutByARestart() {
        let stopped = Self.group(
            "Service Control Manager", 7043, level: 2,
            message: "The Windows Update service did not shut down properly after receiving a preshutdown control.",
            properties: ["Windows Update"])
        let defender = "Security Intelligence Update for Microsoft Defender Antivirus - KB2267602"
        let install = Self.group(
            "Microsoft-Windows-WindowsUpdateClient", 20, level: 2,
            message: "Installation Failure: Windows failed to install the following update with error 0x8024001E: "
                + defender, properties: ["-2145124322", defender])
        for kind in [Plan.Kind.restarts, .coldBoots] {
            let judged = Plan.judgeEvents([stopped, install], during: kind)
            #expect(judged.findings.isEmpty && judged.known.count == 2, "\(judged)")
        }
        // Another service past its preshutdown time-out, and an install that failed with 0x80070643, are findings.
        for other in [
            Self.group("Service Control Manager", 7043, level: 2, properties: ["Print Spooler"]),
            Self.group("Microsoft-Windows-WindowsUpdateClient", 20, level: 2, properties: ["-2147023293", defender]),
        ] {
            #expect(Plan.judgeEvents([other], during: .restarts).findings.map(\.check) == [.events], "\(other)")
        }
    }

    @Test func knowsTheUpdateStacksPreshutdownTimeOuts() {
        func stopped(_ service: String) -> Probe.EventGroup {
            Self.group(
                "Service Control Manager", 7043, level: 2,
                message: "The \(service) service did not shut down properly after receiving a preshutdown control.",
                properties: [service])
        }
        for service in [
            "Windows Update", "Update Orchestrator Service", "Delivery Optimization",
            "Background Intelligent Transfer Service", "Windows Modules Installer",
        ] {
            for kind in [Plan.Kind.restarts, .coldBoots] {
                let judged = Plan.judgeEvents([stopped(service)], during: kind)
                #expect(judged.findings.isEmpty && judged.known.count == 1, "\(service): \(judged)")
            }
        }
        // OSMates' services, a service no Microsoft page ties to Windows Update, and another of Windows'.
        for service in ["OSMates Agent", "VirtioFsSvc", "Windows Update Medic Service", "Print Spooler"] {
            let judged = Plan.judgeEvents([stopped(service)], during: .restarts)
            #expect(judged.findings.map(\.check) == [.events], "\(service)")
        }
    }

    @Test func knowsAServiceStartAShutdownRefused() {
        func start(_ code: String, _ service: String) -> Probe.EventGroup {
            let server = "{E60687F7-01A1-40AA-86AC-DB1CBF673334}"
            return Self.group(
                "Microsoft-Windows-DistributedCOM", 10005, level: 2,
                message: "DCOM got error \"\(code)\" attempting to start the service \(service) with arguments "
                    + "\"Unavailable\" in order to run the server:\n\(server)",
                properties: [code, service, "Unavailable", server])
        }
        for kind in [Plan.Kind.restarts, .coldBoots] {
            for ended in [true, false] {
                let judged = Plan.judgeEvents(
                    [start("1115", "wuauserv"), start("1115", "UsoSvc")], during: kind, endedASession: ended)
                #expect(judged.findings.isEmpty && judged.known.count == 2, "\(judged)")
            }
        }
        // A start that failed for another reason: the service disabled, or not one of Safe Mode's.
        for code in ["1058", "1084"] {
            let judged = Plan.judgeEvents([start(code, "wuauserv")], during: .restarts, endedASession: true)
            #expect(judged.findings.map(\.check) == [.events], "\(code)")
        }
    }

    // Service Control Manager 7024 gives the service's own code as `%%` and the code, which the message spells out.
    @Test func knowsBITSRefusingToStartDuringAShutdown() {
        func ended(_ service: String, _ error: String) -> Probe.EventGroup {
            Self.group(
                "Service Control Manager", 7024, level: 2,
                message: "The \(service) service terminated with the following service-specific error: \r\n"
                    + "A system shutdown is in progress.",
                properties: [service, error])
        }
        func failed(_ error: String) -> Probe.EventGroup {
            let hex = String(UInt32(error) ?? 0, radix: 16, uppercase: true)
            return Self.group(
                "Microsoft-Windows-Bits-Client", 16392, level: 2,
                message: "The BITS service failed to start.  Error 0x\(hex).", properties: [error])
        }
        let bits = "Background Intelligent Transfer Service"
        // The exit code as 1115 or as its HRESULT, signed or not.
        for code in ["%%1115", "%%-2147023781", "%%2147943515"] {
            for kind in [Plan.Kind.restarts, .coldBoots] {
                for session in [true, false] {
                    let judged = Plan.judgeEvents(
                        [ended(bits, code), failed("2147943515")], during: kind, endedASession: session)
                    #expect(judged.findings.isEmpty && judged.known.count == 2, "\(code) \(judged)")
                }
            }
        }
        // A finding names the code, so a code no entry knows shows in the report.
        let missed = Plan.judgeEvents([ended(bits, "%%-2147023143")], during: .restarts)
        #expect(missed.findings.first?.detail.contains("(\(bits), %%-2147023143)") == true, "\(missed)")
        // Another service's end at a shutdown, BITS's end with another code or none, and BITS failing to start
        // disabled (0x80070422) or not installed (0x80070424).
        for other in [
            ended("Windows Search", "%%1115"), ended(bits, "%%-2147023143"),
            Self.group("Service Control Manager", 7024, level: 2, properties: [bits]),
            failed("2147943458"), failed("2147943460"),
        ] {
            #expect(Plan.judgeEvents([other], during: .restarts).findings.map(\.check) == [.events], "\(other)")
        }
    }

    // Service Control Manager 7023 gives the error as `%%` and its code, which the message spells out.
    @Test func knowsSysMainsEndWithAnInvalidHandle() {
        func ended(_ service: String, _ error: String) -> Probe.EventGroup {
            Self.group(
                "Service Control Manager", 7023, level: 2,
                message: "The \(service) service terminated with the following error: \nThe handle is invalid.",
                properties: [service, error])
        }
        for kind in [Plan.Kind.restarts, .coldBoots] {
            let judged = Plan.judgeEvents([ended("SysMain", "%%6")], during: kind)
            #expect(judged.findings.isEmpty && judged.known.count == 1, "\(judged)")
        }
        // SysMain's end with another error, another service's end with this one, and an end that names no error.
        for other in [
            ended("SysMain", "%%1067"), ended("Windows Search", "%%6"),
            Self.group("Service Control Manager", 7023, level: 2, properties: ["SysMain"]),
        ] {
            #expect(Plan.judgeEvents([other], during: .restarts).findings.map(\.check) == [.events], "\(other)")
        }
    }

    @Test func knowsPerUserServicesFailingAtASessionsEnd() {
        func ended(_ service: String, _ error: String) -> Probe.EventGroup {
            Self.group(
                "Service Control Manager", 7023, level: 2,
                message: "The \(service) service terminated with the following error: \r\nClass not registered",
                properties: [service, error])
        }
        func late(_ wait: String, _ service: String) -> Probe.EventGroup {
            Self.group(
                "Service Control Manager", 7009, level: 2,
                message: "A timeout was reached (\(wait) milliseconds) while waiting for the \(service) service to "
                    + "connect.",
                properties: [wait, service])
        }
        let services = ["User Data Access_7cbe8", "User Data Storage_69905", "contact data_1A2B3C"]
        for kind in [Plan.Kind.restarts, .coldBoots] {
            for service in services {
                let groups = [ended(service, "%%2147746132"), ended(service, "%%-2147221164"), late("30000", service)]
                let judged = Plan.judgeEvents(groups, during: kind, endedASession: true)
                #expect(judged.findings.isEmpty && judged.known.count == 3, "\(service) \(judged)")
            }
        }
        // At a boot that ended no signed-in session the finding says so.
        for group in [ended("User Data Access_7cbe8", "%%2147746132"), late("30000", "User Data Storage_69905")] {
            let sessionless = Plan.judgeEvents([group], during: .coldBoots)
            #expect(sessionless.findings.first?.detail.hasSuffix("the cycle ended no signed-in session") == true)
        }
        // A name without a LUID or with another suffix, another code or none, another wait, and a service of the
        // machine's.
        for other in [
            ended("User Data Access", "%%2147746132"), ended("User Data Access_", "%%2147746132"),
            ended("User Data Access_7cbe8x", "%%2147746132"), ended("_7cbe8", "%%2147746132"),
            ended("User Data Access_7cbe8", "%%6"),
            Self.group("Service Control Manager", 7023, level: 2, properties: ["User Data Access_7cbe8"]),
            late("60000", "User Data Storage_69905"), late("30000", "OSMates Agent"), late("30000", "VirtioFsSvc"),
            Self.group("Service Control Manager", 7009, level: 2, properties: ["30000"]),
        ] {
            let judged = Plan.judgeEvents([other], during: .coldBoots, endedASession: true)
            #expect(judged.findings.map(\.check) == [.events], "\(other)")
        }
    }

    @Test func knowsPrinterNotificationsMarkedInteractive() {
        func interactive(_ service: String) -> Probe.EventGroup {
            Self.group(
                "Service Control Manager", 7030, level: 2,
                message: "The \(service) service is marked as an interactive service.  However, the system is "
                    + "configured to not allow interactive services.  This service may not function properly.",
                properties: [service])
        }
        for kind in [Plan.Kind.restarts, .coldBoots] {
            for session in [true, false] {
                let judged = Plan.judgeEvents(
                    [interactive("Printer Extensions and Notifications")], during: kind, endedASession: session)
                #expect(judged.findings.isEmpty && judged.known.count == 1, "\(judged)")
            }
        }
        for service in ["OSMates Agent", "Print Spooler"] {
            #expect(Plan.judgeEvents([interactive(service)], during: .restarts).findings.map(\.check) == [.events])
        }
    }

    @Test func readsAPackagedServersFamily() {
        #expect(
            Plan.packageFamily(ofServer: "Microsoft.LockApp_10.0.26100.9278_neutral__cw5n1h2txyewy!WindowsDefault.m")
                == "Microsoft.LockApp_cw5n1h2txyewy")
        #expect(
            Plan.packageFamily(ofServer: "Microsoft.AAD.BrokerPlugin_1000.19580.1000.2_neutral_neutral_cw5n1h2txyewy!W")
                == "Microsoft.AAD.BrokerPlugin_cw5n1h2txyewy")
        for server in [
            "{1A1F4206-0688-4E7F-BE03-D82EC69DF9A5}", "Microsoft.LockApp_10.0.26100.9278_neutral__cw5n1h2txyewy",
            "Microsoft.LockApp_10.0.26100_neutral__cw5n1h2txyewy!App",
            "Microsoft.LockApp_10.0.26100.9278__cw5n1h2txyewy!A",
            "_10.0.26100.9278_neutral__cw5n1h2txyewy!App", "Microsoft.LockApp_10.0.26100.9278_neutral__cw5n1h2!App",
        ] {
            #expect(Plan.packageFamily(ofServer: server) == nil, "\(server)")
        }
    }

    // Each entry matches more than a provider and an id, and says why it is Windows' own.
    @Test func narrowsEveryKnownError() {
        for known in Plan.knownErrors {
            #expect(known.subjects?.isEmpty == false || known.witness != nil, "\(known)")
            #expect(!known.reason.isEmpty)
            // Any GUID or per-user service is a subject only at a session's end.
            let any = (known.subjects ?? []) + (known.seconds ?? [])
            #expect((!any.contains(.guid) && !any.contains(.perUser)) || known.atASessionsEnd, "\(known)")
        }
        let keys = Plan.knownErrors.map { "\($0.provider.lowercased()) \($0.id) \(String(describing: $0.subjects))" }
        #expect(Set(keys).count == keys.count)
    }

    @Test func judgesOtherErrors() {
        let error = Self.group("Microsoft-Windows-DistributedCOM", 10016, level: 2, message: "The application-specific")
        let known = [Plan.KnownError(provider: "DistributedCOM", id: 10016, reason: "Microsoft: expected")]
        let counted = Plan.judgeEvents([error], during: .restarts, known: known)
        #expect(counted.findings.isEmpty && counted.known.count == 1)

        let failed = Plan.judgeEvents([error], during: .coldBoots, known: [])
        #expect(failed.findings.count == 1)
        let detail = failed.findings.first?.detail ?? ""
        #expect(
            detail.contains("Microsoft-Windows-DistributedCOM") && detail.contains("10016")
                && detail.contains("The application-specific"), "\(detail)")

        #expect(
            Plan.judgeEvents([Self.group("Microsoft-Windows-Time-Service", 134, level: 3)], during: .restarts)
                .findings.isEmpty)
        let updating = Plan.judgeEvents([error], during: .featureUpdate, known: [])
        #expect(updating.findings.isEmpty && updating.recorded.count == 1)
    }

    @Test func judgesTheAgentsCrash() {
        for group in [
            Self.group(
                "Application Error", 1000, level: 2, log: "Application",
                message: "Faulting application name: osmates-agent.exe, version: 0.1.0.0",
                properties: ["osmates-agent.exe", "0.1.0.0"]),
            Self.group(
                "Windows Error Reporting", 1001, level: 4, log: "Application",
                message: "Fault bucket , type 0\r\nEvent Name: APPCRASH\r\nP1: osmates-agent.exe",
                properties: ["", "0", "APPCRASH", "Not available", "0", "osmates-agent.exe"]),
        ] {
            #expect(Plan.judgeEvents([group], during: .restarts).findings.map(\.check) == [.events], "\(group)")
        }
        let other = Plan.judgeEvents(
            [
                Self.group(
                    "Application Error", 1000, level: 2, log: "Application",
                    message: "Faulting application name: SearchHost.exe", properties: ["SearchHost.exe"])
            ], during: .restarts)
        #expect(other.findings.isEmpty && other.recorded.count == 1)
    }

    @Test func readsEventsByRecordID() {
        let range = Probe.LogRange(oldest: 400, newest: 900, from: 850)
        #expect(Plan.nextRead(after: 850, in: range) == (850, false))
        let cleared = Probe.LogRange(oldest: 1, newest: 120, from: 0)
        #expect(Plan.nextRead(after: 850, in: cleared) == (0, true))
        let probe = Self.probe(events: Probe.Events(system: range, application: cleared, groups: [], cut: false))
        #expect(Plan.nextIDs(after: probe) == Plan.EventIDs(system: 900, application: 120))

        let judgement = Plan.judge(
            probe, against: Self.expectation(events: Plan.EventIDs(system: 850, application: 300)))
        #expect(judgement.findings.isEmpty, "\(judgement.findings)")
        #expect(judgement.notes == ["logReset: the Application log's newest record 120 is below 300"])

        // The script read from where the rule says, or the run says it did not.
        let elsewhere = Self.probe(
            events: Probe.Events(
                system: Probe.LogRange(oldest: 400, newest: 900, from: 700), application: cleared, groups: [],
                cut: false))
        let misread = Plan.judge(
            elsewhere, against: Self.expectation(events: Plan.EventIDs(system: 850, application: 300)))
        #expect(misread.findings == [Plan.Finding(.events, "the probe read the System log above 700, not 850")])

        // A guest's id past Int64 is taken as none.
        let huge = Self.probe(
            events: Probe.Events(
                system: Probe.LogRange(oldest: 1, newest: UInt64(Int64.max) + 1, from: 0), application: cleared,
                groups: [], cut: false))
        #expect(Plan.nextIDs(after: huge) == nil)
    }

    // The probe reads System warnings of the first list only and puts it first, so a cut during an update leaves out
    // only what is recorded.
    @Test func putsTheFirstListFirst() {
        let keys = Dictionary(uniqueKeysWithValues: Plan.probeKeys.map { ($0.key, $0.naming) })
        for key in ["system|disk|153", "system|stornvme|129", "system|display|4101", "system|kernel-power|41"] {
            #expect(keys[key] == [], "\(key)")
        }
        #expect(keys["system|whea-logger"] == [])
        #expect(keys["system|service control manager|7031"] == Plan.osmatesServices)
        #expect(keys["application|application error|1000"] == Plan.agentPrograms)
        #expect(keys.keys.allSatisfy { $0 == $0.lowercased() && !$0.contains("microsoft-windows-") })

        var cut = Self.probe()
        cut.events.cut = true
        let updating = Plan.judge(cut, against: Self.expectation(kind: .featureUpdate))
        #expect(updating.findings.isEmpty && updating.notes.contains { $0.contains("more than 50") }, "\(updating)")
        let restarting = Plan.judge(cut, against: Self.expectation(kind: .restarts))
        #expect(restarting.findings.map(\.check) == [.events])
    }

    @Test func judgesTheClock() {
        let sent = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(
            Plan.judgeClock(
                guest: sent.addingTimeInterval(0.2 + 1.9), sent: sent, received: sent.addingTimeInterval(0.4),
                elapsed: 0) == nil)
        #expect(
            Plan.judgeClock(
                guest: sent.addingTimeInterval(0.1 - 2.3), sent: sent, received: sent.addingTimeInterval(0.2),
                elapsed: 0)?.check == .clock)
        // The probe's own time after the read narrows the span.
        let (offset, allowed) = Plan.clockOffset(
            guest: sent.addingTimeInterval(0.5), sent: sent, received: sent.addingTimeInterval(9), elapsed: 8)
        #expect(abs(offset) < 0.001 && abs(allowed - 2.5) < 0.001)
    }

    static let mac = "52-54-00-12-34-56"

    static func probe(
        boot: Int64 = 1_800_000_000_000, marker: Probe.Marker = Probe.Marker(found: "aa", written: "bb"),
        display: Probe.Display = Probe.Display(found: true, status: "OK", code: 0, width: 1920, height: 1080),
        network: Probe.Network? = nil, devices: [Probe.Device] = [], uuid: String = "ABCD-1234",
        events: Probe.Events? = nil
    ) -> Probe {
        Probe(
            utc: 1_800_000_000_100, elapsed: 0, boot: boot, build: "26300.9711", uuid: uuid, display: display,
            network: network
                ?? Probe.Network(
                    found: true, status: "Up", mac: mac,
                    addresses: [Probe.Address(address: "192.168.64.5", origin: "Dhcp")], gateway: "192.168.64.1",
                    fetched: Int64(Plan.fetchBytes)),
            marker: marker, devices: devices,
            events: events
                ?? Probe.Events(
                    system: Probe.LogRange(oldest: 1, newest: 900, from: 850),
                    application: Probe.LogRange(oldest: 1, newest: 300, from: 300), groups: [], cut: false),
            minidumps: [], memoryDump: nil)
    }

    static func expectation(
        kind: Plan.Kind = .restarts, marker: String? = "aa", uuid: String? = "abcd-1234",
        events: Plan.EventIDs? = Plan.EventIDs(system: 850, application: 300)
    ) -> Plan.Expectation {
        let sent = Date(timeIntervalSince1970: 1_800_000_000)
        return Plan.Expectation(
            kind: kind, bootTime: 1_799_999_000_000, macAddress: "52:54:00:12:34:56", marker: marker, uuid: uuid,
            events: events, sent: sent, received: sent.addingTimeInterval(0.2),
            screenshot: Plan.Screenshot(width: 1920, height: 1080, isOneColour: false))
    }

    @Test func passesAGoodBoot() {
        #expect(Plan.judge(Self.probe(), against: Self.expectation()).findings.isEmpty)
    }

    @Test func judgesTheMarker() {
        #expect(Plan.judge(Self.probe(), against: Self.expectation(marker: "aa")).findings.isEmpty)
        for found in ["cc", nil] {
            let probe = Self.probe(marker: Probe.Marker(found: found, written: "dd"))
            #expect(Plan.judge(probe, against: Self.expectation(marker: "aa")).findings.map(\.check) == [.disk])
        }
        let first = Self.probe(marker: Probe.Marker(found: nil, written: "dd"))
        #expect(Plan.judge(first, against: Self.expectation(marker: nil)).findings.isEmpty)

        // A cycle redone after a cut between the checkpoint's write and the move finds either marker.
        var pending = Self.expectation(marker: "aa")
        pending.pendingMarker = "bb"
        for found in ["aa", "bb"] {
            let probe = Self.probe(marker: Probe.Marker(found: found, written: "ee"))
            #expect(Plan.judge(probe, against: pending).findings.isEmpty, "\(found)")
        }
        let other = Plan.judge(Self.probe(marker: Probe.Marker(found: "cc", written: "ee")), against: pending)
        #expect(other.findings == [Plan.Finding(.disk, "the marker written before the boot reads cc, not aa or bb")])
    }

    @Test func keepsTheMarkerThroughAMove() {
        // The first probe, then one that found the expected or the pending marker.
        #expect(
            Plan.markersBeforeTheMove(Probe.Marker(found: nil, written: "aa"), marker: nil, pending: nil) == (nil, "aa")
        )
        #expect(
            Plan.markersBeforeTheMove(Probe.Marker(found: "aa", written: "bb"), marker: "aa", pending: nil) == (
                "aa", "bb"
            ))
        #expect(
            Plan.markersBeforeTheMove(Probe.Marker(found: "bb", written: "cc"), marker: "aa", pending: "bb") == (
                "bb", "cc"
            ))
        // A marker that failed its check is still expected, so a redone cycle fails as the cut one did.
        #expect(
            Plan.markersBeforeTheMove(Probe.Marker(found: "zz", written: "cc"), marker: "aa", pending: nil) == (
                "aa", "cc"
            ))
    }

    @Test func judgesTheDisplayNetworkAndDevices() {
        func checks(_ probe: Probe, _ expected: Plan.Expectation = Self.expectation()) -> [Plan.Check] {
            Plan.judge(probe, against: expected).findings.map(\.check)
        }
        #expect(
            checks(
                Self.probe(display: Probe.Display(found: true, status: "Error", code: 28, width: 1920, height: 1080)))
                == [.display])
        var oneColour = Self.expectation()
        oneColour.screenshot?.isOneColour = true
        #expect(checks(Self.probe(), oneColour) == [.display])
        var smaller = Self.expectation()
        smaller.screenshot?.width = 1024
        #expect(checks(Self.probe(), smaller) == [.display])

        func network(
            status: String = "Up", address: String = "192.168.64.5", fetched: Int64 = Int64(Plan.fetchBytes)
        ) -> Probe.Network {
            Probe.Network(
                found: true, status: status, mac: Self.mac,
                addresses: [Probe.Address(address: address, origin: "Dhcp")],
                gateway: "192.168.64.1", fetched: fetched)
        }
        #expect(checks(Self.probe(network: network(status: "Disconnected"))) == [.network])
        #expect(checks(Self.probe(network: network(address: "169.254.10.2"))) == [.network])
        #expect(checks(Self.probe(network: network(fetched: 15 << 20))) == [.network])

        let broken = Probe.Device(id: "PCI\\VEN_1AF4&DEV_1042\\3&1", name: "Disk", code: 10, present: true)
        #expect(checks(Self.probe(devices: [broken])) == [.devices])
        let absent = Probe.Device(id: "USB\\VID_1209&PID_0006\\1", name: "Mouse", code: 45, present: false)
        #expect(checks(Self.probe(devices: [absent])) == [])
        #expect(checks(Self.probe(uuid: "FFFF-0000")) == [.identity])
        #expect(checks(Self.probe(boot: 1_799_999_000_000)) == [.restarted])
    }

    // By the EditionID Windows runs, which an edition upgrade after the install changes.
    @Test func picksTheImage() throws {
        let images = [
            Plan.WindowsImage(index: 1, name: "Windows 11 Home", edition: "Core"),
            Plan.WindowsImage(index: 4, name: "Windows 11 Education", edition: "Education"),
            Plan.WindowsImage(index: 6, name: "Windows 11 Pro", edition: "Professional"),
            Plan.WindowsImage(index: 7, name: "Windows 11 Pro N", edition: "ProfessionalN"),
        ]
        #expect(try Plan.imageIndex(in: images, edition: "Professional") == 6)
        #expect(try Plan.imageIndex(in: images, edition: "professionaln") == 7)
        #expect(try Plan.imageIndex(in: images, edition: "Education") == 4)
        #expect(throws: Plan.NoImage(edition: "Enterprise", images: [images[0]])) {
            try Plan.imageIndex(in: [images[0]], edition: "Enterprise")
        }
        #expect(throws: Plan.NoImage.self) { try Plan.imageIndex(in: images, edition: "") }
        #expect(Plan.NoImage(edition: "Enterprise", images: [images[0]]).description.contains("Windows 11 Home (Core)"))
    }

    @Test func readsSetupCodes() {
        #expect(Plan.SetupResult(code: 0xC190_0210) == .proceeds)
        for code: UInt32 in [0xC190_0200, 0xC190_0204] {
            guard case .refused = Plan.SetupResult(code: code) else {
                Issue.record("\(Plan.hex(code)) is not a refusal")
                continue
            }
        }
        for (code, words) in [
            (0xC190_020E, "free space"), (0xC190_0208, "incompatible app"), (0xC190_0215, "no install image"),
            (0xC190_0107, "cleanup"), (0xC190_0216, "rollback is pending"),
        ] as [(UInt32, String)] {
            let result = Plan.SetupResult(code: code)
            guard case .failed(_, let reason) = result else {
                Issue.record("\(Plan.hex(code)) is not a failure")
                continue
            }
            #expect(reason.contains(words) && result.description.hasPrefix(Plan.hex(code)), "\(result)")
        }
        #expect(Plan.SetupResult(hex: "C1900210\r\n") == Plan.SetupResult(code: UInt32(bitPattern: -1_047_526_896)))
        #expect(Plan.SetupResult(hex: "C1900210") == .proceeds)
        #expect(Plan.SetupResult(hex: "not a code") == nil)

        for code in ["C1900101", "80070070", "8007000D\r\n"] {
            #expect(Plan.SetupResult.isError(hex: code), "\(code)")
        }
        for code in ["00000000", "00000BC2", "7FFFFFFF", "C190010", "C1900101A", "+1900101", nil] as [String?] {
            #expect(!Plan.SetupResult.isError(hex: code), "\(code ?? "nil")")
        }
    }

    // The wait reads "$u $b $c" until a marker or an error code; Setup's restart to its next phase writes a code that
    // is no error before the /PostOOBE marker.
    @Test func readsTheUpgradesEnd() {
        let restarting = Plan.UpgradeMarkers("False False 00000000")
        #expect(!restarting.upgraded && !restarting.rolledBack && restarting.code == "00000000" && !restarting.ended)
        #expect(!Plan.UpgradeMarkers("False False ").ended && Plan.UpgradeMarkers("False False ").code == nil)
        #expect(!Plan.UpgradeMarkers("").ended)

        let upgraded = Plan.UpgradeMarkers("True False 00000000")
        #expect(upgraded.ended && Plan.upgradeOutcome(upgraded, done: true) == .upgraded)
        let rolledBack = Plan.UpgradeMarkers("True True C1900101")
        #expect(rolledBack.ended && Plan.upgradeOutcome(rolledBack, done: true) == .rolledBack)
        let failed = Plan.UpgradeMarkers("False False C1900208")
        #expect(failed.ended && Plan.upgradeOutcome(failed, done: true) == .failed)
        #expect(Plan.upgradeOutcome(nil, done: true) == .failed)
        #expect(Plan.upgradeOutcome(restarting, done: false) == .timedOut)
        #expect(Plan.upgradeOutcome(upgraded, done: false) == .timedOut)
    }

    @Test func endsAnUpdatesWaitAtOnceForAMachineThatIsOff() {
        let off: Set<VirtualMachineState> = [.stopped, .failed, .suspended, .offline]
        for state in VirtualMachineState.allCases {
            var reads = 0
            let look = Plan.looksAtTheUpdate(state) {
                reads += 1
                return false
            }
            if off.contains(state) {
                #expect(look == .off && look.endsTheWait && reads == 0, "\(state)")
            } else {
                #expect(look == .going && !look.endsTheWait && reads == 1, "\(state)")
            }
        }
        #expect(Plan.looksAtTheUpdate(.stopped) { true } == .off)

        let ended = Plan.looksAtTheUpdate(.running) { true }
        #expect(ended == .ended && ended.endsTheWait)
        #expect(Plan.looksAtTheUpdate(nil) { false } == .going)
        #expect(Plan.looksAtTheUpdate(nil) { true } == .ended)
    }

    @Test func judgesTheAudit() {
        let start = [AuditProblem(file: "audit-1.jsonl", line: 4, kind: .changed, detail: "changed")]
        let new = AuditProblem(file: "audit-7.jsonl", line: 12, kind: .missing, detail: "a record is missing")
        #expect(Plan.auditFindings(start: start, end: start).isEmpty)
        let findings = Plan.auditFindings(start: start, end: start + [new])
        #expect(findings == [Plan.Finding(.audit, "audit-7.jsonl line 12: a record is missing")])
    }

    @Test func measuresSleep() {
        let (awake, slept) = Plan.slept(continuous: .seconds(600), suspending: .seconds(420))
        #expect(awake == 420 && slept == 180)
        #expect(Plan.slept(continuous: .seconds(90), suspending: .seconds(90)) == (90, 0))
    }

    static func cycle(_ phase: String, _ index: Int, agent: Double, slept: Double = 0, findings: [Plan.Finding] = [])
        -> Plan.Cycle
    {
        var cycle = Plan.Cycle(phase: phase, index: index, kind: .restarts, started: .now)
        cycle.agent = agent
        cycle.awake = agent + 20
        cycle.slept = slept
        cycle.findings = findings
        return cycle
    }

    @Test func summarizesTimes() throws {
        let cycles = (1...20).map { Self.cycle("restarts-1", $0, agent: Double($0), slept: $0 == 7 ? 300 : 0) }
        let summary = try #require(Plan.summaries(of: cycles, in: try Plan.select("restarts-1:20")).first)
        #expect(summary.cycles == 20 && summary.failures == 0 && summary.slept == 300)
        #expect(summary.agent == Plan.Percentiles(p50: 10, p95: 19, max: 20))
        #expect(Plan.percentiles(of: []) == nil)
    }

    static func read(_ phase: String, _ index: Int, worker: Int32, footprint: UInt64, peak: UInt64? = nil)
        -> Plan.Cycle
    {
        var cycle = Self.cycle(phase, index, agent: 30)
        cycle.worker = worker
        cycle.footprint = footprint
        cycle.footprintPeak = peak ?? footprint
        return cycle
    }

    // Each phase's largest peak, and a restart phase's one worker's growth, which no check judges (ADR-0149).
    @Test func summarizesFootprints() throws {
        let restarts = [
            Self.read("restarts-1", 1, worker: 100, footprint: 6_700 << 20),
            Self.read("restarts-1", 2, worker: 100, footprint: 6_750 << 20, peak: 6_950 << 20),
            Self.read("restarts-1", 3, worker: 100, footprint: 6_780 << 20),
        ]
        let cold = [
            Self.read("cold-boots-1", 1, worker: 200, footprint: 6_600 << 20, peak: 6_650 << 20),
            Self.read("cold-boots-1", 2, worker: 300, footprint: 6_900 << 20),
        ]
        let summaries = Plan.summaries(of: restarts + cold, in: try Plan.select("restarts-1:3,cold-boots-1:2"))
        #expect(summaries.map(\.footprintPeak) == [6_950 << 20, 6_900 << 20])
        #expect(summaries.map(\.workerGrowth) == [80 << 20, nil])
        let none = Plan.summaries(
            of: [Self.cycle("restarts-1", 1, agent: 30)], in: try Plan.select("restarts-1:1"))
        #expect(none.first?.footprintPeak == nil && none.first?.workerGrowth == nil)
    }

    // A recovery's new worker in a restart phase is no growth of the first one's.
    @Test func growsOnlyOverThePhasesFirstWorker() throws {
        let cycles = [
            Self.read("restarts-1", 1, worker: 100, footprint: 6_700 << 20),
            Self.read("restarts-1", 2, worker: 100, footprint: 6_740 << 20),
            Self.read("restarts-1", 3, worker: 400, footprint: 6_000 << 20),
            Self.read("restarts-1", 4, worker: 400, footprint: 6_900 << 20),
        ]
        let summary = try #require(Plan.summaries(of: cycles, in: try Plan.select("restarts-1:4")).first)
        #expect(summary.workerGrowth == 40 << 20)
        #expect(summary.footprintPeak == 6_900 << 20)
    }

    static func passed(_ edit: (inout Plan.Report) -> Void = { _ in }) -> Plan.Report {
        var report = report()
        report.cycles = [Self.cycle("restarts-1", 1, agent: 30)]
        report.cycles[0].worker = 4_242
        report.cycles[0].footprint = (6 << 30) + (300 << 20)
        report.cycles[0].footprintPeak = (6 << 30) + (365 << 20)
        report.memoryBudget = (6 << 30) + (768 << 20)
        report.resumes = [
            Plan.Resume(
                phase: "restarts-1", cycle: 1, cause: .processEnded, at: Date(timeIntervalSince1970: 1_800_000_100))
        ]
        report.displaySizes =
            DisplaySizeCheck.judge(
                DisplaySizeCheck.Reading(
                    machine: .linuxVirtualization, step: .displayChange, scale: 2,
                    asked: DisplaySizeCheck.Size(width: 2264, height: 1496),
                    window: DisplayWindowReading(
                        display: 0, width: 1132, height: 748, screenScale: 2,
                        shown: DisplaySpec(width: 2264, height: 1496, scale: 2)),
                    sizes: Dictionary(
                        uniqueKeysWithValues: DisplaySizeCheck.Source.allCases.map {
                            ($0, DisplaySizeCheck.Size(width: 2264, height: 1496))
                        }))
            ).pairs
        edit(&report)
        report.conclude(at: report.started.addingTimeInterval(5 * 3600))
        return report
    }

    @Test func recordsOnlyAFullCleanPass() throws {
        let record = Plan.Record(report: Self.passed())
        #expect(record.isRecordable(version: "0.2.0"))
        #expect(record.displaySizes.count == DisplaySizeCheck.Source.allCases.count)
        #expect(record.displaySizes.allSatisfy { $0.matches })
        #expect(record.resumes.map(\.cause) == [.processEnded])
        #expect(!record.isRecordable(version: "0.3.0"))
        #expect(
            !Plan.Record(report: Self.passed { $0.selection = [Plan.Phase("restarts-1", .restarts, count: 3)] })
                .isRecordable(version: "0.2.0"))
        #expect(!Plan.Record(report: Self.passed { $0.clean = false }).isRecordable(version: "0.2.0"))
        #expect(
            !Plan.Record(report: Self.passed { $0.cycles[0].findings = [Plan.Finding(.clock, "3 s")] })
                .isRecordable(version: "0.2.0"))
        #expect(!Plan.Record(report: Self.passed { $0.wasAbandoned = true }).isRecordable(version: "0.2.0"))
        #expect(!Plan.Record(report: Self.passed { $0.interrupted = "10 GB free" }).isRecordable(version: "0.2.0"))
        #expect(!Plan.Record(report: Self.passed { $0.notRun = 3 }).isRecordable(version: "0.2.0"))
        var installed = Plan.Record(report: Self.passed { $0.build = .installed })
        #expect(installed.isRecordable(version: "0.2.0"))
        installed.version = "0.1.0"
        #expect(!installed.isRecordable(version: "0.2.0"))
    }

    @Test func encodesTheRecordStably() throws {
        let report = Self.passed {
            $0.findings = [
                Plan.Finding(
                    .crash, "/Users/someone/Library/Logs/DiagnosticReports/osmatesd-1.ips on Someones-Mac-mini")
            ]
        }
        let data = try Plan.Record(report: report).encoded()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"source\" : \"preferred-mode\""), "the displays phase's pairs: \(text)")
        for personal in ["someone", "Someones-Mac-mini", "/Users/", ".build/soak"] {
            #expect(!text.localizedCaseInsensitiveContains(personal), "\(personal) in \(text)")
        }
        #expect(text.contains("\"started\" : \"2027-01-15T08:00:00Z\""), "\(text)")
        #expect(text.contains("\"memoryBudget\" : \((6 << 30) + (768 << 20))"), "\(text)")
        #expect(text.contains("\"footprintPeak\" : \((6 << 30) + (365 << 20))"), "the phase's peak: \(text)")
        #expect(text.contains("\"workerGrowth\" : 0"), "\(text)")
        let keys = text.split(separator: "\n").filter { $0.hasPrefix("  \"") }.map { $0.split(separator: "\"")[1] }
        #expect(keys == keys.sorted(), "\(keys)")
        #expect(try Plan.Record(report: report).encoded() == data)
        let decoded = try Plan.decoder.decode(Plan.Record.self, from: data)
        #expect(decoded == Plan.Record(report: report))
    }

    @Test func slugsTheChip() {
        #expect(Plan.Record(report: Self.passed()).chipSlug == "apple-m4-pro")
        #expect(Plan.chipSlug("Apple M4 Pro") == "apple-m4-pro")
        #expect(Plan.chipSlug("Apple M1") == "apple-m1")
        #expect(Plan.chipSlug("Apple M5 Max") == "apple-m5-max")
    }

    static let probeJSON = """
        {"utc":1800000000100,"elapsed":4.25,"boot":1799999990000,"build":"26300.9711",\
        "uuid":"4C4C4544-0000-1010-8000-B4C04F0E5A32",\
        "display":{"found":true,"status":"OK","code":0,"width":1920,"height":1080},\
        "network":{"found":true,"status":"Up","mac":"52-54-00-12-34-56",\
        "addresses":[{"address":"192.168.64.5","origin":"Dhcp"}],"gateway":"192.168.64.1","fetched":16777216},\
        "marker":{"found":null,"written":"0f0e"},\
        "devices":[{"id":"USB\\\\VID_1209&PID_0006\\\\1","name":"Mouse","code":45,"present":false}],\
        "events":{"system":{"oldest":1,"newest":900,"from":-1},"application":{"oldest":1,"newest":300,"from":-1},\
        "groups":[{"log":"System","provider":"Microsoft-Windows-Kernel-Power","id":41,"level":1,"count":1,\
        "message":"The system has rebooted without cleanly shutting down first.",\
        "properties":["0","0","0","0","0","false","0"]}],"cut":false},\
        "minidumps":[],"memoryDump":null}
        """

    @Test func decodesAProbe() throws {
        let probe = try JSONDecoder().decode(Probe.self, from: Data(Self.probeJSON.utf8))
        #expect(probe.marker.found == nil && probe.events.groups.first?.id == 41 && probe.devices.count == 1)
        #expect(Plan.date(milliseconds: probe.utc) == Date(timeIntervalSince1970: 1_800_000_000.1))
        #expect(Plan.bugcheck(of: try #require(probe.events.groups.first)) == nil, "BugcheckCode 0 is no bugcheck")

        let long = String(repeating: "x", count: 300)
        let groups = (1...50).map { index in
            Probe.EventGroup(
                log: "System", provider: "Provider\(index)", id: index, level: 3, message: long, properties: [])
        }
        var cut = probe
        cut.events.groups = groups
        cut.events.cut = true
        let data = try JSONEncoder().encode(cut)
        let decoded = try JSONDecoder().decode(Probe.self, from: data)
        #expect(decoded.events.groups.count == 50 && decoded.events.groups.allSatisfy { $0.message.count == 300 })
        let judged = Plan.judge(decoded, against: Self.expectation())
        #expect(judged.findings.contains { $0.check == .events && $0.detail.contains("more than 50") })
    }
}
