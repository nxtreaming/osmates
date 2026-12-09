import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// ADR-0114: the worker installs the app's driver set at the agent's hand-out, before the agent serves, every tool by
// its full path from files read back by digest; a guest restart cuts it once.
@Suite(.timeLimit(.minutes(1))) struct RunnerWindowsDriversTests {
    let engine = FakeEngine()
    let files = FakeWindowsDriverFiles()
    let set = FakeWindowsDriverFiles.set
    let pass: WindowsDriverPass

    init() {
        pass = WindowsDriverPass(
            set: FakeWindowsDriverFiles.set.id, name: FakeWindowsDriverFiles.set.name, snapshot: UUID(),
            snapshotName: "Before Windows drivers fake drivers 1.0, 2026-11-02 09:14")
    }

    var spec: VirtualMachineSpec {
        VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 4 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/win/firmware.fd"), variables: URL(filePath: "/win/nvram.bin"),
                    processor: .standard)),
            disks: [DiskSpec(image: URL(filePath: "/win/disk.img"))],
            network: .nat(macAddress: .randomLocallyAdministered()), display: DisplaySpec(width: 1920, height: 1200),
            guestSystem: .windows, windowsDriverPass: pass)
    }

    // Each command line that holds a key exits with its code; pnputil keeps a driver unless told.
    static func exits(_ codes: [String: Int32] = [:], output: String = "") -> FakeGuestAgent.Responder {
        { command in
            let line = command.arguments.joined(separator: " ")
            let code = codes.first { line.contains($0.key) }?.value ?? (line.contains("pnputil.exe") ? 259 : 0)
            return GuestCommandResult(exitCode: code, standardOutput: Data((code == 0 ? "" : output).utf8))
        }
    }

    func running(
        _ spec: VirtualMachineSpec? = nil, codes: [String: Int32] = [:], output: String = "",
        retryFor: Duration = .milliseconds(150), driverDisplayWait: Duration = .milliseconds(200),
        driverPassLimit: Duration = .seconds(15 * 60), carriesFiles: Bool = true,
        installerRetryEvery: Duration = .milliseconds(20), clock: any Clock<Duration> = SuspendingClock(),
        prepare: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (
        runner: VirtualMachineRunner, machine: FakeMachine, coordinator: FakeWorkerCoordinator,
        run: Task<Void, Never>
    ) {
        let spec = spec ?? self.spec
        let responder = Self.exits(codes, output: output)
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: .windows)
            guest.responder = responder
            prepare(guest)
        }
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let timing = VirtualMachineRunner.Timing(
            guestAgentWait: .seconds(5), heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(200),
            agentLostAfter: .seconds(10), unresponsiveAfter: .seconds(20), pasteWait: .milliseconds(100),
            driverPassLimit: driverPassLimit, driverDisplayWait: driverDisplayWait,
            installerRetryEvery: installerRetryEvery, installerRetryFor: retryFor, gpuDrawsAfterLogin: .seconds(30),
            clock: clock)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], timing: timing,
            guestAgents: .success(FakeGuestAgent.packages), windowsDriverFiles: carriesFiles ? files : nil,
            driverSet: set)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.last)
        return (runner, machine, coordinator, run)
    }

    func stop(_ machine: FakeMachine, _ run: Task<Void, Never>) async throws {
        machine.finish(with: .stopped)
        try await value(of: run)
    }

    static func installed(_ events: [VirtualMachineEvent.Kind]) -> WindowsDriverReport? {
        events.lazy.compactMap { if case .windowsDriversInstalled(let report) = $0 { report } else { nil } }.first
    }

    static func notInstalled(_ events: [VirtualMachineEvent.Kind]) -> String? {
        events.lazy.compactMap { if case .windowsDriversNotInstalled(let reason, _) = $0 { reason } else { nil } }.first
    }

    func ended(_ coordinator: FakeWorkerCoordinator) async throws {
        try await eventually {
            Self.installed(coordinator.events) != nil || Self.notInstalled(coordinator.events) != nil
        }
    }

    func started(_ machine: FakeMachine) -> [String] {
        machine.guest.journal.filter { $0.hasPrefix("start ") }
    }

    static let stopsService = "start " + WindowsGuestTool.stopService("VirtioFsSvc").arguments.joined(separator: " ")
    static let startsService = "start " + WindowsGuestTool.startService("VirtioFsSvc").arguments.joined(separator: " ")
    static let setsTheDrive = "start " + WindowsGuestTool.setSharesMountPoint.arguments.joined(separator: " ")

    @Test func stagesAndReadsBackEveryFileBeforeTheFirstTool() async throws {
        let (_, machine, coordinator, run) = try await running()
        try await ended(coordinator)

        let journal = machine.guest.journal
        let made = journal.lastIndex { $0.contains("cmd.exe /c if not exist") && $0.contains(" mkdir ") }
        let firstWrite = journal.firstIndex { $0.hasPrefix("write ") }
        let lastDigest = journal.lastIndex { $0.hasPrefix("digest ") && $0.contains("\\Drivers\\") }
        let firstTool = journal.firstIndex { $0.contains("pnputil.exe") }
        #expect(made != nil && firstWrite != nil && made! < firstWrite!, "\(journal)")
        #expect(lastDigest != nil && firstTool != nil && lastDigest! < firstTool!, "\(journal)")
        #expect(
            Set(journal.filter { $0.hasPrefix("digest ") && $0.contains("\\Drivers\\") }).count == set.files.count)
        #expect(files.reads.count == set.files.count)
        for command in machine.guest.commands {
            #expect(command.arguments[0].hasPrefix("C:\\Windows\\System32\\"), "\(command.arguments)")
            #expect(command.environment == WindowsGuestTool.environment, "\(command.arguments)")
            #expect(command.user == nil && !command.runsOnDesktop)
        }
        let report = try #require(Self.installed(coordinator.events))
        #expect(report.results.map(\.item) == [.viogpudo, .netkvm, .viofs, .winFsp, .virtiofs, .service])
        #expect(report.results.map(\.outcome) == [.kept, .kept, .kept, .done, .replaced, .started])
        try await stop(machine, run)
    }

    @Test func installsBeforeTheAgentIsAnnouncedAndServes() async throws {
        let (_, machine, coordinator, run) = try await running()
        try await eventually { coordinator.events.contains { if case .agentConnected = $0 { true } else { false } } }

        let events = coordinator.events
        let installing = events.firstIndex(of: .windowsDriversInstalling(set: pass.name, snapshot: pass.snapshotName))
        let installed = events.firstIndex { if case .windowsDriversInstalled = $0 { true } else { false } }
        let connected = events.firstIndex { if case .agentConnected = $0 { true } else { false } }
        #expect(installing != nil && installed != nil && connected != nil, "\(events)")
        #expect(installing! < installed! && installed! < connected!, "\(events)")
        try await stop(machine, run)
    }

    // VirtioFsSvc stops, and its stop is waited for, before viofs and virtiofs.exe change; it starts last, waited for.
    @Test func stopsTheSharesServiceAroundItsDriverAndProgram() async throws {
        let (_, machine, coordinator, run) = try await running()
        try await ended(coordinator)

        let starts = started(machine)
        func index(_ text: String) -> Int? { starts.firstIndex { $0.contains(text) } }
        let stopped = try #require(starts.firstIndex(of: Self.stopsService))
        let viofs = try #require(index("viofs.inf"))
        let copy = try #require(index("/c copy /y"))
        let registry = try #require(index("reg.exe add HKLM\\Software\\VirtIO-FS /v FileSystemName"))
        let drive = try #require(starts.firstIndex(of: Self.setsTheDrive))
        let failure = try #require(index("sc.exe failure VirtioFsSvc"))
        let started = try #require(starts.firstIndex(of: Self.startsService))
        let delete = try #require(index("/c del /f /q"))
        #expect(stopped < viofs && viofs < copy && failure < started && started < delete, "\(starts)")
        #expect(stopped < drive && registry < drive && drive < started, "\(starts)")
        #expect(starts.contains { $0.contains("sc.exe config VirtioFsSvc") })
        try await stop(machine, run)
    }

    @Test func copiesVirtiofsOnlyWhenItsDigestDiffers() async throws {
        let program = FakeWindowsDriverFiles.contents(of: "viofs", "virtiofs.exe")
        let (_, machine, coordinator, run) = try await running { guest in
            guest[file: ShareServiceSettings.program] = program
        }
        try await ended(coordinator)

        #expect(!started(machine).contains { $0.contains("/c copy /y") })
        #expect(Self.installed(coordinator.events)?.results.first { $0.item == .virtiofs }?.outcome == .kept)
        try await stop(machine, run)
    }

    @Test func createsTheServiceWhenItIsMissing() async throws {
        let (_, machine, coordinator, run) = try await running(codes: ["sc.exe query": 1060])
        try await ended(coordinator)

        let starts = started(machine)
        #expect(starts.contains { $0.contains("sc.exe create VirtioFsSvc binPath=") }, "\(starts)")
        #expect(!starts.contains { $0.contains("sc.exe config") })
        try await stop(machine, run)
    }

    // 1618: another installation runs; tried again, then the pass ends with the service started again and the files
    // gone. Each try takes 50 ms of the runner's clock, which moves only then, so three fit the 120 ms.
    @Test func triesWinFspAgainWhileAnotherInstallationRuns() async throws {
        let clock = ManualClock()
        let codes: [String: Int32] = ["msiexec.exe": 1618]
        let exits = Self.exits(codes)
        let (_, machine, coordinator, run) = try await running(
            codes: codes, retryFor: .milliseconds(120), installerRetryEvery: .zero, clock: clock
        ) {
            $0.responder = { command in
                if command.arguments.joined(separator: " ").contains("msiexec.exe") {
                    clock.advance(by: .milliseconds(50))
                }
                return await exits(command)
            }
        }
        try await ended(coordinator)

        let reason = try #require(Self.notInstalled(coordinator.events))
        #expect(reason.contains("another Windows installation ran"), "\(reason)")
        let starts = started(machine)
        #expect(starts.filter { $0.contains("msiexec.exe /i") }.count == 3, "\(starts)")
        #expect(starts.last { $0 == Self.stopsService || $0 == Self.startsService } == Self.startsService)
        #expect(starts.contains { $0.contains("/c del /f /q") })
        #expect(Self.installed(coordinator.events) == nil)
        try await stop(machine, run)
    }

    @Test func deletesEachFileByNameAndEachFolderWithoutS() async throws {
        let (_, machine, coordinator, run) = try await running()
        try await ended(coordinator)

        let starts = started(machine)
        let deleted = starts.filter { $0.contains("/c del /f /q ") }
        #expect(deleted.count == set.files.count)
        let removed = starts.filter { $0.contains("cmd.exe /c rmdir ") }
        #expect(removed.count == set.folders.count + 2 && removed.allSatisfy { !$0.contains("/s") }, "\(removed)")
        #expect(removed.last == "start C:\\Windows\\System32\\cmd.exe /c rmdir C:\\Program Files\\OSMates\\Drivers")
        #expect(machine.guest.journal.filter { $0.hasPrefix("write ") }.allSatisfy { $0.contains(set.stagingFolder) })
        try await stop(machine, run)
    }

    @Test func runsNothingAfterADigestThatDiffers() async throws {
        let corrupted = "\(set.stagedFolder("viogpudo"))\\viogpudo.sys"
        let (_, machine, coordinator, run) = try await running { guest in guest.corrupt(writesTo: corrupted) }
        try await ended(coordinator)

        let reason = try #require(Self.notInstalled(coordinator.events))
        #expect(reason.contains("viogpudo/viogpudo.sys back with SHA-256"), "\(reason)")
        #expect(!started(machine).contains { $0.contains("pnputil.exe") || $0.contains("msiexec.exe") })
        try await stop(machine, run)
    }

    // A program that waits keeps the pass going: a request waits for it, a paste does not.
    @Test func requestsWaitForThePassAndAPasteSaysWhy() async throws {
        let msiexec = "\(WindowsGuestTool.systemFolder)\\msiexec.exe"
        let (runner, machine, coordinator, run) = try await running { guest in guest.endless = [msiexec] }
        try await eventually { started(machine).contains { $0.contains("msiexec.exe /i") } }
        let passing = ContinuousClock.now

        let request = Task { try await runner.guest(.info) }
        do {
            try await runner.pasteText("hello")
            Issue.record("a paste's wait went through")
        } catch ServiceError.guestAgentUnavailable(let reason) {
            #expect(reason.contains("The guest agent is installing Windows drivers fake drivers 1.0"), "\(reason)")
        }
        let wait = try await runner.waitForAgent(upTo: .milliseconds(200))
        // The agent answered after the pass began, however late a loaded runner's heartbeats come.
        let sincePass = ContinuousClock.now - passing
        #expect(wait.agent == nil && GuestWait.readiness(sincePass).verdict(wait.silence) == .wait, "\(wait.silence)")
        #expect(!coordinator.events.contains { if case .agentConnected = $0 { true } else { false } })

        let process = try #require(machine.guest.startedProcesses.last)
        machine.guest.end(process, exitCode: 0)
        _ = try await request.value
        #expect(coordinator.events.contains { if case .agentConnected = $0 { true } else { false } })
        try await stop(machine, run)
    }

    // A restart or a lost connection cuts the pass, which the next hand-out finishes; a second cut ends it.
    @Test(arguments: [true, false]) func runsAgainOnceAfterACut(restartsGuest: Bool) async throws {
        let (_, machine, coordinator, run) = try await running { guest in
            guest.cut(atStart: 3, restartsGuest: restartsGuest)
        }
        try await ended(coordinator)

        #expect(Self.installed(coordinator.events) != nil)
        #expect(
            coordinator.events.filter { if case .windowsDriversInstalling = $0 { true } else { false } }.count == 1)
        #expect(started(machine).filter { $0.contains("mkdir") }.count == 2 + set.folders.count)
        try await stop(machine, run)
    }

    @Test func aSecondCutEndsThePass() async throws {
        let (_, machine, coordinator, run) = try await running { guest in
            guest.cut(atStart: 3, restartsGuest: true)
            guest.cut(atStart: 6, restartsGuest: true)
        }
        try await ended(coordinator)

        #expect(Self.notInstalled(coordinator.events) == "Windows restarted twice during the drivers' installation")
        try await eventually { coordinator.events.contains { if case .agentConnected = $0 { true } else { false } } }
        try await stop(machine, run)
    }

    @Test func aFinishedPassDoesNotRunAgainAfterARestart() async throws {
        let (_, machine, coordinator, run) = try await running()
        try await eventually { coordinator.events.contains { if case .agentConnected = $0 { true } else { false } } }
        let tools = started(machine).count

        machine.guest.restartAgent()
        machine.emit(.restarted(lastScreen: nil))
        try await eventually { machine.guestAgentConnections >= 2 }
        try await Task.sleep(for: .milliseconds(200))

        #expect(started(machine).count == tools)
        try await stop(machine, run)
    }

    // An agent that stops answering while its connection stays ends the pass; the next cold start tries again.
    @Test func aLostAgentEndsThePass() async throws {
        let (_, machine, coordinator, run) = try await running { guest in
            guest.loseAnswers(of: "process/start", count: 100)
        }
        try await ended(coordinator)

        let reason = try #require(Self.notInstalled(coordinator.events))
        #expect(reason.hasPrefix("the guest agent did not answer"), "\(reason)")
        #expect(
            coordinator.events.contains(.windowsDriversNotInstalled(reason: reason, retries: true)))
        try await stop(machine, run)
    }

    // A tool the guest cannot start ends the pass with the agent's reason.
    @Test func aMissingToolEndsThePass() async throws {
        let (_, machine, coordinator, run) = try await running { guest in
            guest.refuseToStart(
                "\(WindowsGuestTool.systemFolder)\\pnputil.exe", because: "The system cannot find the file")
        }
        try await ended(coordinator)

        let reason = try #require(Self.notInstalled(coordinator.events))
        #expect(reason.contains("pnputil.exe did not start: The system cannot find the file"), "\(reason)")
        try await stop(machine, run)
    }

    // A set is offered once: a failed step is in the record, with the tool's words in the event only.
    @Test func aFailedStepStillReportsTheSet() async throws {
        let (_, machine, coordinator, run) = try await running(codes: ["netkvm.inf": 5], output: "Access is denied.")
        try await ended(coordinator)

        let report = try #require(Self.installed(coordinator.events))
        let netkvm = try #require(report.results.first { $0.item == .netkvm })
        #expect(netkvm.outcome == .failed && netkvm.exitCode == 5 && netkvm.output == "Access is denied.")
        try await stop(machine, run)
    }

    // The service's wait writes its reason as it is; Windows PowerShell's progress records in CLIXML stay out.
    @Test func aServiceThatDoesNotStartSaysWhyWithoutPowerShellsRecords() async throws {
        let start = WindowsGuestTool.startService("VirtioFsSvc").arguments
        let progress =
            "#< CLIXML\r\n" + #"<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">"#
            + #"<Obj S="progress" RefId="0"><MS><S N="Activity">Preparing modules</S></MS></Obj></Objs>"#
        let (_, machine, coordinator, run) = try await running { guest in
            let exits = Self.exits()
            guest.responder = { command in
                guard command.arguments == start else { return await exits(command) }
                return GuestCommandResult(
                    exitCode: 1, standardOutput: Data("Cannot start service VirtioFsSvc.".utf8),
                    standardError: Data(progress.utf8))
            }
        }
        try await ended(coordinator)

        let report = try #require(Self.installed(coordinator.events))
        let service = try #require(report.results.first { $0.item == .service })
        #expect(service.outcome == .failed && service.output == "Cannot start service VirtioFsSvc.")
        try await stop(machine, run)
    }

    @Test func stagesADriverForADeviceTheRunLacks() async throws {
        var spec = spec
        spec.network = nil
        let (_, machine, coordinator, run) = try await running(spec)
        try await ended(coordinator)

        #expect(Self.installed(coordinator.events)?.results.first { $0.item == .netkvm }?.outcome == .staged)
        try await stop(machine, run)
    }

    // viogpudo installed and the firmware framebuffer still shown: the event names the snapshot that undoes it.
    @Test func saysWhenTheDisplayDriverDidNotStart() async throws {
        let (_, machine, coordinator, run) = try await running(codes: ["viogpudo.inf": 0]) { _ in }
        machine.displaySource = .firmware
        try await ended(coordinator)

        let report = try #require(Self.installed(coordinator.events))
        #expect(report.displayDidNotStart)
        #expect(
            VirtualMachineEvent.Kind.windowsDriversInstalled(report).description.hasSuffix(
                "Snapshot \"\(pass.snapshotName)\" undoes the change."))
        try await stop(machine, run)
    }

    // The GPU shows once its driver went in, before the pass looks for it.
    @Test func saysNothingOfTheDisplayWhenTheGPUShows() async throws {
        let (engine, codes) = (engine, ["viogpudo.inf": Int32(0)])
        let exits = Self.exits(codes)
        let (_, machine, coordinator, run) = try await running(codes: codes) {
            $0.responder = { command in
                if command.arguments.joined(separator: " ").contains("viogpudo.inf") {
                    engine.machines.last?.displaySource = .gpu
                }
                return await exits(command)
            }
        }
        try await ended(coordinator)

        let report = try #require(Self.installed(coordinator.events))
        #expect(report.results.first?.outcome == .installed && !report.displayDidNotStart)
        #expect(!VirtualMachineEvent.Kind.windowsDriversInstalled(report).description.contains("undoes the change"))
        try await stop(machine, run)
    }

    // An imported Windows keeps the firmware's framebuffer as a monitor beside the GPU's until display/set: a pass that
    // installed viogpudo on a machine with the OSMATES disc asks for the machine's display once (ADR-0117).
    @Test(arguments: [(true, 0), (true, 3010), (false, 0), (true, 259)])
    func anImportsPassThatInstalledTheDisplayDriverSetsTheDisplayOnce(_ hasDisc: Bool, _ code: Int32) async throws {
        var spec = spec
        spec.guestToolsDisc = hasDisc ? URL(filePath: "/win/agent.iso") : nil
        let (_, machine, coordinator, run) = try await running(spec, codes: ["viogpudo.inf": code]) { _ in }
        machine.displaySource = .gpu
        try await ended(coordinator)

        // The machine's own display/set at the agent's answer, and the import's one more.
        let expected = hasDisc && code != 259 ? 2 : 1
        try await eventually { machine.guest.displays.count >= expected }
        try await Task.sleep(for: .milliseconds(300))
        #expect(machine.guest.displays.count == expected)
        try await stop(machine, run)
    }

    // A firmware report the pass held is judged at its end, as the engine's report of a fall back.
    @Test func judgesAHeldFirmwareReportOnceThePassEnds() async throws {
        let msiexec = "\(WindowsGuestTool.systemFolder)\\msiexec.exe"
        let (_, machine, coordinator, run) = try await running { guest in guest.endless = [msiexec] }
        try await eventually { started(machine).contains { $0.contains("msiexec.exe /i") } }

        machine.show(.firmware)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!coordinator.events.contains { if case .displayFellBack = $0 { true } else { false } })
        let process = try #require(machine.guest.startedProcesses.last)
        machine.guest.end(process, exitCode: 0)
        try await ended(coordinator)

        try await eventually { coordinator.events.contains(.displayFellBack(reason: VirtualMachineRunner.gpuStopped)) }
        try await stop(machine, run)
    }

    // The bound ends the pass, and what it stopped and staged is put back past it. The runner's clock moves only as
    // msiexec answers, 400 ms each, so the third try passes the 1 s bound however long the staging took.
    @Test func aPassPastItsBoundStartsTheServiceAgainAndCleansUp() async throws {
        let clock = ManualClock()
        let codes: [String: Int32] = ["msiexec.exe": 1618]
        let exits = Self.exits(codes)
        let (_, machine, coordinator, run) = try await running(
            codes: codes, retryFor: .seconds(30), driverPassLimit: .seconds(1), installerRetryEvery: .zero,
            clock: clock
        ) {
            $0.responder = { command in
                if command.arguments.joined(separator: " ").contains("msiexec.exe") {
                    clock.advance(by: .milliseconds(400))
                }
                return await exits(command)
            }
        }
        try await ended(coordinator)

        let reason = try #require(Self.notInstalled(coordinator.events))
        #expect(reason.hasPrefix("it did not finish within"), "\(reason)")
        let starts = started(machine)
        let stopped = try #require(starts.firstIndex(of: Self.stopsService))
        let lastInstall = try #require(starts.lastIndex { $0.contains("msiexec.exe /i") })
        let restarted = try #require(starts.lastIndex(of: Self.startsService))
        #expect(stopped < lastInstall && lastInstall < restarted, "\(starts)")
        #expect(starts.filter { $0.contains("/c del /f /q ") }.count == set.files.count)
        #expect(starts.filter { $0.contains("cmd.exe /c rmdir ") }.count == set.folders.count + 2)
        try await stop(machine, run)
    }

    // A stop closes the agent's connection as Windows shuts down: the pass ends as stopped, not cut.
    @Test func aStopDuringThePassEndsItAsStopped() async throws {
        let msiexec = "\(WindowsGuestTool.systemFolder)\\msiexec.exe"
        let (runner, machine, coordinator, run) = try await running { guest in guest.endless = [msiexec] }
        try await eventually { started(machine).contains { $0.contains("msiexec.exe /i") } }
        machine.ignoreStopRequests()

        await runner.stop()
        try await eventually(timeout: .seconds(30)) { machine.stopRequests > 0 }
        machine.guest.disconnect()
        try await ended(coordinator)

        #expect(
            coordinator.events.contains(
                .windowsDriversNotInstalled(reason: DriverPass.stopped, retries: true)), "\(coordinator.events)")
        try await stop(machine, run)
    }

    @Test func refusesAPassForAnotherSet() async throws {
        var spec = spec
        spec.windowsDriverPass?.set = "0123456789abcdef"
        let (_, machine, coordinator, run) = try await running(spec)
        try await ended(coordinator)

        #expect(
            Self.notInstalled(coordinator.events) == "this worker carries driver set \(set.id), not 0123456789abcdef")
        #expect(!machine.guest.journal.contains { $0.contains(WindowsDriverSet.stagingParent) })
        try await stop(machine, run)
    }

    @Test func refusesAPassWithoutTheAppsFiles() async throws {
        let (_, machine, coordinator, run) = try await running(carriesFiles: false)
        try await ended(coordinator)

        #expect(Self.notInstalled(coordinator.events) == "this worker has none of the app's Windows driver files")
        #expect(!machine.guest.journal.contains { $0.contains(WindowsDriverSet.stagingParent) })
        try await stop(machine, run)
    }

    // The window's subtitle says Installing Windows Drivers while the pass runs.
    @Test func reportsThePassWhileItRuns() async throws {
        let msiexec = "\(WindowsGuestTool.systemFolder)\\msiexec.exe"
        let (runner, machine, coordinator, run) = try await running { guest in guest.endless = [msiexec] }
        let reports = LatestReport(await runner.reports())
        try await eventually { started(machine).contains { $0.contains("msiexec.exe /i") } }

        try await eventually { reports.report?.isInstallingDrivers == true }
        let process = try #require(machine.guest.startedProcesses.last)
        machine.guest.end(process, exitCode: 0)
        try await ended(coordinator)
        try await eventually { reports.report?.isInstallingDrivers == false }
        try await stop(machine, run)
    }

    // Basic Display serves while a driver installs: the engine's reports wait for the pass's end.
    @Test func holdsTheDisplaysReportsDuringThePass() async throws {
        let msiexec = "\(WindowsGuestTool.systemFolder)\\msiexec.exe"
        let (_, machine, coordinator, run) = try await running { guest in guest.endless = [msiexec] }
        try await eventually { started(machine).contains { $0.contains("msiexec.exe /i") } }

        machine.show(.firmware)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!coordinator.events.contains { if case .displayFellBack = $0 { true } else { false } })
        machine.show(.gpu)
        let process = try #require(machine.guest.startedProcesses.last)
        machine.guest.end(process, exitCode: 0)
        try await ended(coordinator)
        try await Task.sleep(for: .milliseconds(200))

        #expect(!coordinator.events.contains { if case .displayFellBack = $0 { true } else { false } })
        try await stop(machine, run)
    }
}
