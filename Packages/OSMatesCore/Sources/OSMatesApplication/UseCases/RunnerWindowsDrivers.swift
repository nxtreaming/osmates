import Foundation
import OSMatesDomain

// The app's Windows driver set, installed through the agent at its hand-out and before it serves, once a run: every
// tool by its full path as LocalSystem, from files read back by digest in a folder only administrators write. A guest
// restart that cuts it gets one more try at the next hand-out (ADR-0114).
extension VirtualMachineRunner {
    var driverPassIsDue: Bool {
        assignment?.spec.windowsDriverPass != nil && !driverPassSettled
    }

    var installingDriversText: String {
        if let graphicsDriverWork { return "The guest agent is \(graphicsDriverWork)" }
        return "The guest agent is installing Windows drivers \(assignment?.spec.windowsDriverPass?.name ?? "")"
    }

    func installDrivers(with agent: any GuestAgent) async {
        guard let pass = assignment?.spec.windowsDriverPass else { return }
        isInstallingDrivers = true
        publish { $0.isInstallingDrivers = true }
        if driverPassCuts == 0 {
            await record(.windowsDriversInstalling(set: pass.name, snapshot: pass.snapshotName))
        }
        let started = ContinuousClock.now
        var passed = DriverPass(set: driverSet, restarts: guestRestarts, since: guestNow)
        let end: DriverPass.End
        do {
            end = .installed(try await install(pass, with: agent, in: &passed))
        } catch let failure as DriverPass.End {
            end = failure
        } catch {
            end = passed.end(for: error, agent: agent, runner: self)
        }
        if case .notInstalled = end, passed.serviceStopped, agent.isConnected {
            _ = try? await runTool(
                WindowsGuestTool.startService(passed.set.service.name), with: agent, in: &passed, recovering: true)
        }
        if passed.staged, agent.isConnected, end != .cut {
            await cleanUp(passed.set, with: agent, in: &passed)
        }
        isInstallingDrivers = false
        publish { $0.isInstallingDrivers = false }
        switch end {
        case .installed(let report):
            driverPassSettled = true
            log(
                "The Windows drivers \(pass.name) installed in \(ContinuousClock.now - started): \(report.results.spoken)."
            )
            await record(.windowsDriversInstalled(report))
            // An imported Windows keeps the firmware's framebuffer as a monitor beside the GPU's until display/set,
            // which the first logon gives a machine OSMates installed (ADR-0117).
            let display = report.results.first { $0.item == .viogpudo }?.outcome
            if assignment?.spec.guestToolsDisc != nil, display == .installed || display == .installedAtRestart {
                await resizing?.applyOnce()
            }
        case .notInstalled(let reason):
            driverPassSettled = true
            log("The Windows drivers \(pass.name) were not installed: \(reason)")
            await record(.windowsDriversNotInstalled(reason: reason, retries: true))
        case .cut:
            driverPassCuts += 1
            if driverPassCuts >= 2 {
                driverPassSettled = true
                await record(
                    .windowsDriversNotInstalled(
                        reason: "Windows restarted twice during the drivers' installation", retries: true))
            } else {
                log("Windows restarted during the drivers' installation; it runs again at the agent's next answer.")
            }
        }
        await judgeHeldDisplaySource()
    }

    private func install(_ pass: WindowsDriverPass, with agent: any GuestAgent, in passed: inout DriverPass)
        async throws -> WindowsDriverReport
    {
        let set = passed.set
        guard pass.set == set.id else {
            throw DriverPass.End.notInstalled("this worker carries driver set \(set.id), not \(pass.set)")
        }
        guard let files = windowsDriverFiles else {
            throw DriverPass.End.notInstalled("this worker has none of the app's Windows driver files")
        }
        try await stage(set, from: files, with: agent, in: &passed)
        let spec = assignment?.spec
        var results = [WindowsDriverResult]()
        for driver in set.drivers {
            guard let item = WindowsDriverResult.Item(driver: driver) else { continue }
            // viofs's device is in use while the shares' service runs.
            if driver.folder == WindowsDriver.fileSystem.folder {
                try await stopService(set.service, with: agent, in: &passed)
            }
            let inf = "\(set.stagedFolder(driver.folder))\\\(driver.setupFile)"
            let result = try await runTool(
                WindowsGuestTool.pnputil.request(["/add-driver", inf, "/install"]), with: agent, in: &passed)
            let hasDevice =
                switch item {
                case .viogpudo: spec?.hasVirtioGPU == true
                case .netkvm: spec?.network != nil
                default: true
                }
            results.append(
                Self.result(
                    item, result, WindowsDriverResult(item: item, pnputil: result.exitCode, hasDevice: hasDevice)))
        }
        results.append(try await installWinFsp(set, with: agent, in: &passed))
        results.append(try await placeServiceProgram(set, with: agent, in: &passed))
        results.append(try await setUpService(set.service, with: agent, in: &passed))
        var displayDidNotStart = false
        if results.first(where: { $0.item == .viogpudo })?.outcome == .installed, spec?.hasVirtioGPU == true {
            displayDidNotStart = await !gpuShows(within: timing.driverDisplayWait, in: passed)
        }
        return WindowsDriverReport(pass, results: results, displayDidNotStart: displayDidNotStart)
    }

    // Folders made as the first logon makes its own, files written in chunks and read back before anything runs.
    private func stage(
        _ set: WindowsDriverSet, from files: any WindowsDriverFiles, with agent: any GuestAgent,
        in passed: inout DriverPass
    ) async throws {
        passed.staged = true
        for folder in set.folders {
            let path = set.stagedFolder(folder)
            let made = try await runTool(
                WindowsGuestTool.cmd.request(["/c", "if", "not", "exist", path, "mkdir", path]), with: agent,
                in: &passed)
            guard made.exitCode == 0 else {
                throw DriverPass.End.notInstalled(
                    "\(path) could not be made: \(Self.output(of: made) ?? "mkdir exited with \(made.exitCode ?? -1)")")
            }
        }
        for file in set.files {
            let data: Data
            do {
                data = try files.contents(of: file)
            } catch {
                throw DriverPass.End.notInstalled(String(describing: error))
            }
            let path = Self.stagedPath(of: file, in: set)
            var offset = 0
            repeat {
                let end = min(offset + GuestFile.maximumChunk, data.count)
                try passed.check(runner: self, agent: agent)
                try await agent.write(
                    GuestFileWrite(
                        path: path, offset: UInt64(offset), data: data.subdata(in: offset..<end), truncates: offset == 0
                    ))
                offset = end
            } while offset < data.count
            passed.written.append(path)
        }
        for file in set.files {
            try passed.check(runner: self, agent: agent)
            let digest = try await agent.digest(ofFile: Self.stagedPath(of: file, in: set))
            guard digest.sha256 == file.sha256 else {
                throw DriverPass.End.notInstalled(
                    "the guest read \(file) back with SHA-256 \(GuestText.quoted(digest.sha256)), not \(file.sha256)")
            }
        }
    }

    private static func stagedPath(of file: WindowsDriverFile, in set: WindowsDriverSet) -> String {
        "\(set.stagedFolder(file.folder))\\\(file.name)"
    }

    // Tried again every `installerRetryEvery` while another installation runs, for `installerRetryFor` of guest time.
    private func installWinFsp(_ set: WindowsDriverSet, with agent: any GuestAgent, in passed: inout DriverPass)
        async throws -> WindowsDriverResult
    {
        let installer = set.installer
        let msi = "\(set.stagedFolder(installer.folder))\\\(installer.installer)"
        let request = WindowsGuestTool.msiexec.request(["/i", msi, "/qn", "/norestart"])
        let first = guestNow
        while true {
            let result = try await runTool(request, with: agent, in: &passed)
            let judged = WindowsDriverResult(msiexec: result.exitCode)
            guard judged.outcome == .notRun else { return Self.result(.winFsp, result, judged) }
            let tried = guestTime(since: first)
            guard tried + timing.installerRetryEvery <= timing.installerRetryFor else {
                throw DriverPass.End.notInstalled(
                    "another Windows installation ran for \(timing.installerRetryFor.spoken), and WinFsp's waited")
            }
            log("Windows Installer runs another installation (1618); WinFsp is tried again.")
            try? await sleep(for: timing.installerRetryEvery)
        }
    }

    private func placeServiceProgram(_ set: WindowsDriverSet, with agent: any GuestAgent, in passed: inout DriverPass)
        async throws -> WindowsDriverResult
    {
        let folder = WindowsDriver.fileSystem.folder
        guard let wanted = set.drivers.first(where: { $0.folder == folder })?.files[ShareServiceSettings.programName]
        else { return WindowsDriverResult(item: .virtiofs, outcome: .notRun) }
        try passed.check(runner: self, agent: agent)
        let installed = try? await agent.digest(ofFile: ShareServiceSettings.program)
        if installed?.sha256 == wanted {
            return WindowsDriverResult(item: .virtiofs, outcome: .kept)
        }
        let source = "\(set.stagedFolder(folder))\\\(ShareServiceSettings.programName)"
        let copied = try await runTool(
            WindowsGuestTool.cmd.request(["/c", "copy", "/y", source, ShareServiceSettings.program]), with: agent,
            in: &passed)
        return Self.result(
            .virtiofs, copied,
            WindowsDriverResult(
                item: .virtiofs, outcome: copied.exitCode == 0 ? .replaced : .failed, exitCode: copied.exitCode))
    }

    // The registry values and drive, the service as the first logon creates it, made anew only when it is missing, and
    // its start.
    private func setUpService(_ service: ShareServiceSettings, with agent: any GuestAgent, in passed: inout DriverPass)
        async throws -> WindowsDriverResult
    {
        var failure = passed.serviceFailure
        func failed(_ result: GuestCommandResult) -> WindowsDriverResult {
            Self.result(
                .service, result, WindowsDriverResult(item: .service, outcome: .failed, exitCode: result.exitCode))
        }
        for arguments in service.registryArguments {
            let result = try await runTool(WindowsGuestTool.reg.request(arguments), with: agent, in: &passed)
            if result.exitCode != 0, failure == nil { failure = failed(result) }
        }
        let mountPoint = try await runTool(WindowsGuestTool.setSharesMountPoint, with: agent, in: &passed)
        if mountPoint.exitCode != 0, failure == nil { failure = failed(mountPoint) }
        let query = try await runTool(WindowsGuestTool.sc.request(["query", service.name]), with: agent, in: &passed)
        // ERROR_SERVICE_DOES_NOT_EXIST.
        let creating = query.exitCode == 1060
        let configured = try await runTool(
            WindowsGuestTool.sc.request(service.serviceArguments(creating: creating)), with: agent, in: &passed)
        if configured.exitCode != 0, failure == nil { failure = failed(configured) }
        let actions = try await runTool(WindowsGuestTool.sc.request(service.failureArguments), with: agent, in: &passed)
        if actions.exitCode != 0, failure == nil { failure = failed(actions) }
        let started = try await runTool(WindowsGuestTool.startService(service.name), with: agent, in: &passed)
        passed.serviceStopped = started.exitCode != 0
        if started.exitCode != 0, failure == nil { failure = failed(started) }
        return failure ?? WindowsDriverResult(item: .service, outcome: .started)
    }

    private func stopService(_ service: ShareServiceSettings, with agent: any GuestAgent, in passed: inout DriverPass)
        async throws
    {
        let stopped = try await runTool(WindowsGuestTool.stopService(service.name), with: agent, in: &passed)
        passed.serviceStopped = true
        if stopped.exitCode != 0 {
            passed.serviceFailure = Self.result(
                .service, stopped, WindowsDriverResult(item: .service, outcome: .failed, exitCode: stopped.exitCode))
        }
    }

    // Each written file by its name, then each folder without /s, deepest first; Drivers goes only once empty.
    private func cleanUp(_ set: WindowsDriverSet, with agent: any GuestAgent, in passed: inout DriverPass) async {
        for path in passed.written {
            _ = try? await runTool(
                WindowsGuestTool.cmd.request(["/c", "del", "/f", "/q", path]), with: agent, in: &passed,
                recovering: true)
        }
        for folder in set.folders.map(set.stagedFolder) + [set.stagingFolder, WindowsDriverSet.stagingParent] {
            _ = try? await runTool(
                WindowsGuestTool.cmd.request(["/c", "rmdir", folder]), with: agent, in: &passed, recovering: true)
        }
        passed.written = []
    }

    // One Microsoft tool to its end, with the first KiB of each stream. Putting back what the pass changed is not held
    // to the pass's bound.
    func runTool(
        _ request: GuestProcessRequest, with agent: any GuestAgent, in passed: inout DriverPass,
        recovering: Bool = false
    ) async throws -> GuestCommandResult {
        try passed.check(runner: self, agent: agent, enforcingLimit: !recovering)
        let tool = request.arguments.first ?? ""
        let started = ContinuousClock.now
        let process: GuestProcessStart
        do {
            process = try await agent.startProcess(request, id: GuestProcessID.makeProcess(), again: false)
        } catch ServiceError.guestRequestFailed(let reason) where agent.isConnected {
            // A tool the guest cannot start, with the agent's reason.
            throw DriverPass.End.notInstalled(
                "\(tool) did not start: \(GuestText.capped(GuestText.printable(reason)))")
        }
        let channel = AgentProcessChannel(agent: agent, process: process.process)
        let result = try await channel.complete(input: nil, outputLimit: GuestText.maximumLength)
        await channel.releaseWhenAnswered()
        log(
            "Driver pass: \(request.arguments.dropFirst().first ?? "") of \(tool) exited with "
                + "\(result.exitCode.map(String.init) ?? "nothing") in \(ContinuousClock.now - started).")
        return result
    }

    // The service's waits are Windows PowerShell scripts; the other tools write no CLIXML.
    static func output(of result: GuestCommandResult) -> String? {
        let text =
            (String(decoding: result.standardOutput, as: UTF8.self) + " "
            + PowerShellStandardError.text(of: result.standardError)).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : GuestText.printable(text)
    }

    // A failure carries what the tool wrote.
    private static func result(
        _ item: WindowsDriverResult.Item, _ command: GuestCommandResult, _ judged: WindowsDriverResult
    ) -> WindowsDriverResult {
        var result = judged
        result.item = item
        if result.isFailure {
            result.output = output(of: command)
        }
        return result
    }

    // Whether the GPU shows within `wait` of guest time; a run without a display never does.
    private func gpuShows(within wait: Duration, in passed: DriverPass) async -> Bool {
        let since = guestNow
        while guestTime(since: since) < wait {
            guard let machine, await machine.isRunning, !isShuttingDown, guestRestarts == passed.restarts else {
                return true
            }
            if (try? await machine.displayState())?.source == .gpu { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }
}

// One run of the pass: the set, the guest restarts when it began, and what it changed so far.
struct DriverPass {
    enum End: Error, Equatable {
        case installed(WindowsDriverReport)
        case notInstalled(String)
        // A guest restart or a lost connection, which the next hand-out of the run takes up once.
        case cut
    }

    let set: WindowsDriverSet
    let restarts: Int
    let since: SuspendingClock.Instant
    var staged = false
    var written: [String] = []
    var serviceStopped = false
    var serviceFailure: WindowsDriverResult?

    init(set: WindowsDriverSet, restarts: Int, since: SuspendingClock.Instant) {
        self.set = set
        self.restarts = restarts
        self.since = since
    }

    static let stopped = "the machine stopped during the drivers' installation"

    // Before each request: of a machine that is not stopping, whose shutdown closes the agent's connection, on a guest
    // that did not restart, within the bound.
    func check(runner: isolated VirtualMachineRunner, agent: any GuestAgent, enforcingLimit: Bool = true) throws {
        if runner.isShuttingDown {
            throw End.notInstalled(Self.stopped)
        }
        if !agent.isConnected || runner.guestRestarts != restarts {
            throw End.cut
        }
        if enforcingLimit, runner.guestTime(since: since) >= runner.timing.driverPassLimit {
            throw End.notInstalled("it did not finish within \(runner.timing.driverPassLimit.spoken)")
        }
    }

    func end(for error: any Error, agent: any GuestAgent, runner: isolated VirtualMachineRunner) -> End {
        if runner.isShuttingDown {
            return .notInstalled(Self.stopped)
        }
        if !agent.isConnected || runner.guestRestarts != restarts {
            return .cut
        }
        return .notInstalled(
            "the guest agent did not answer: \(GuestText.capped(GuestText.printable(String(describing: error))))")
    }
}
