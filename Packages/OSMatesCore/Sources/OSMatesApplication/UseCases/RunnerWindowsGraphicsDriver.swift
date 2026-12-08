import Foundation
import OSMatesDomain

// Once a boot of a Windows machine with a virtio GPU, at the agent's hand-out after the driver set's pass and before
// the agent serves: the accelerated GPU drives with the app's Windows 3D driver package, installed on that GPU's device
// alone, and a start on the 2D GPU removes the package, which binds that GPU too and fails there. TdrDebugMode, which
// the package writes, goes back to Windows' default. Each step runs as LocalSystem through the agent, every tool by
// its full path, within the pass's bound; nothing restarts Windows (ADR-0193).
extension VirtualMachineRunner {
    // An installation's runs set up the machine and have no step; the machine's next start has it.
    var graphicsDriverCheckIsDue: Bool {
        guard installation == nil, let spec = assignment?.spec, spec.guestSystem == .windows, spec.hasVirtioGPU else {
            return false
        }
        return graphicsDriverBoot != guestRestarts
    }

    func checkGraphicsDriver(with agent: any GuestAgent, identity: GuestAgentIdentity) async {
        graphicsDriverBoot = guestRestarts
        #if DEBUG
            if assignment?.spec.ownGraphicsDriver == true {
                log(
                    "The Windows 3D driver step leaves the GPU's driver as it is: Secure Boot is off on this clone, "
                        + "which runs its own test-signed driver (Debug build).")
                return
            }
        #endif
        guard let gpu = await machine?.virtioGPU else { return }
        let package = graphicsDriver
        let devices: [GuestDeviceDriver]
        do {
            devices = try await agent.deviceDrivers(matching: WindowsGraphicsDriver.gpuID)
        } catch {
            log(
                "The Windows 3D driver was not checked: the guest agent did not list the GPU's drivers: \(Self.words(error))"
            )
            return
        }
        var passed = DriverPass(set: driverSet, restarts: guestRestarts, since: guestNow)
        switch package.step(for: gpu, devices: devices) {
        case .none:
            return
        case .keep:
            await resetTimeoutDetection(with: agent, in: &passed)
        case .install(let replacing):
            beginDriverChange("installing the Windows 3D driver \(package.name)", agent: agent, identity: identity)
            await installGraphicsDriver(package, replacing: replacing, with: agent, in: &passed)
            await endDriverChange()
        case .remove(let infs):
            let published = await packages(infs, of: package, with: agent, in: &passed)
            guard !published.isEmpty else { return }
            beginDriverChange("removing the Windows 3D driver", agent: agent, identity: identity)
            await removeGraphicsDriver(published, with: agent, in: &passed)
            await endDriverChange()
        }
    }

    // Guest requests wait as during the driver set's pass, and display reports are held until it ends (ADR-0114).
    private func beginDriverChange(_ work: String, agent: any GuestAgent, identity: GuestAgentIdentity) {
        setAgent(.installingDrivers(agent, identity, since: guestNow))
        graphicsDriverWork = work
        isInstallingDrivers = true
        publish { $0.isInstallingDrivers = true }
    }

    private func endDriverChange() async {
        graphicsDriverWork = nil
        isInstallingDrivers = false
        publish { $0.isInstallingDrivers = false }
        await judgeHeldDisplaySource()
    }

    private func installGraphicsDriver(
        _ package: WindowsGraphicsDriver, replacing: [String], with agent: any GuestAgent, in passed: inout DriverPass
    ) async {
        let started = guestNow
        do {
            guard let files = windowsDriverFiles else {
                throw DriverPass.End.notInstalled("this worker has none of the app's Windows driver files")
            }
            try await stage(package, from: files, with: agent, in: &passed)
            try passed.check(runner: self, agent: agent)
            let restarts: Bool
            do {
                restarts = try await agent.installDriver(
                    package.stagedSetupFile, on: WindowsGraphicsDriver.acceleratedGPUID)
            } catch ServiceError.guestRequestFailed(let reason) where agent.isConnected {
                throw DriverPass.End.notInstalled(
                    "Windows refused it: \(GuestText.capped(GuestText.printable(reason)))")
            }
            log(
                "The Windows 3D driver \(package.name) is installed on the accelerated GPU in "
                    + "\(guestTime(since: started))\(restarts ? "; Windows finishes at its next restart" : "").")
            await resetTimeoutDetection(with: agent, in: &passed)
            for inf in await packages(replacing, of: package, with: agent, in: &passed) {
                let removed = try await runTool(
                    WindowsGuestTool.pnputil.request(["/delete-driver", inf]), with: agent, in: &passed)
                if removed.exitCode != 0 {
                    log("The older Windows 3D driver \(inf) stays in the driver store: \(Self.outcome(of: removed)).")
                }
            }
        } catch DriverPass.End.notInstalled(let reason) {
            log("The Windows 3D driver \(package.name) was not installed: \(reason)")
        } catch {
            log("The Windows 3D driver \(package.name) was not installed: \(Self.words(error))")
        }
        if agent.isConnected, guestRestarts == passed.restarts {
            _ = try? await runTool(
                WindowsGuestTool.cmd.request([
                    "/c", "if", "exist", package.stagingFolder, "rmdir", "/s", "/q", package.stagingFolder,
                ]),
                with: agent, in: &passed, recovering: true)
            _ = try? await runTool(
                WindowsGuestTool.cmd.request(["/c", "rmdir", WindowsDriverSet.stagingParent]), with: agent, in: &passed,
                recovering: true)
        }
    }

    // A device keeps a freed INF name, which Windows gives the next package it publishes, so the file's bytes decide.
    private func packages(
        _ infs: [String], of package: WindowsGraphicsDriver, with agent: any GuestAgent, in passed: inout DriverPass
    ) async -> [String] {
        var published = [String]()
        for inf in infs {
            guard (try? passed.check(runner: self, agent: agent)) != nil else { break }
            let digest = try? await agent.digest(ofFile: WindowsGraphicsDriver.publishedSetupFile(inf))
            if let digest, package.setupFileDigests.contains(digest.sha256) {
                published.append(inf)
            }
        }
        return published
    }

    // The zip written in chunks and read back by digest, then unpacked by Windows' own tar beside it.
    private func stage(
        _ package: WindowsGraphicsDriver, from files: any WindowsDriverFiles, with agent: any GuestAgent,
        in passed: inout DriverPass
    ) async throws {
        let data: Data
        do {
            data = try files.contents(of: package.file)
        } catch {
            throw DriverPass.End.notInstalled(String(describing: error))
        }
        let folder = package.stagingFolder
        let made = try await runTool(
            WindowsGuestTool.cmd.request(["/c", "if", "not", "exist", folder, "mkdir", folder]), with: agent,
            in: &passed)
        guard made.exitCode == 0 else {
            throw DriverPass.End.notInstalled("\(folder) could not be made: \(Self.outcome(of: made))")
        }
        var offset = 0
        repeat {
            let end = min(offset + GuestFile.maximumChunk, data.count)
            try passed.check(runner: self, agent: agent)
            try await agent.write(
                GuestFileWrite(
                    path: package.stagedFile, offset: UInt64(offset), data: data.subdata(in: offset..<end),
                    truncates: offset == 0))
            offset = end
        } while offset < data.count
        try passed.check(runner: self, agent: agent)
        let digest = try await agent.digest(ofFile: package.stagedFile)
        guard digest.sha256 == package.file.sha256 else {
            throw DriverPass.End.notInstalled(
                "the guest read \(package.file) back with SHA-256 \(GuestText.quoted(digest.sha256)), not "
                    + package.file.sha256)
        }
        let unpacked = try await runTool(
            WindowsGuestTool.tar.request(["-x", "-f", package.stagedFile, "-C", folder]), with: agent, in: &passed)
        guard unpacked.exitCode == 0 else {
            throw DriverPass.End.notInstalled("tar did not unpack \(package.file): \(Self.outcome(of: unpacked))")
        }
    }

    // pnputil takes each published INF off the devices it drives and out of the driver store, and the package's
    // TdrDebugMode and EnablePreemption with it; the 2D GPU then takes viogpudo again.
    private func removeGraphicsDriver(_ infs: [String], with agent: any GuestAgent, in passed: inout DriverPass) async {
        for inf in infs {
            do {
                let request = WindowsGuestTool.pnputil.request(["/delete-driver", inf, "/uninstall"])
                var removed = try await runTool(request, with: agent, in: &passed)
                var tries = 1
                // Windows refuses the delete as in use while it still restarts the 2D GPU on viogpudo.
                while removed.exitCode == Self.infInUseByDevices, tries < Self.removalTries {
                    try? await sleep(for: timing.driverRemovalRetryEvery)
                    removed = try await runTool(request, with: agent, in: &passed)
                    tries += 1
                }
                switch removed.exitCode {
                case 0: log("The Windows 3D driver \(inf) is removed, as the machine runs on the 2D GPU.")
                case 3010, 1641:
                    log(
                        "The Windows 3D driver \(inf) is removed once Windows restarts, as the machine runs on the 2D GPU."
                    )
                default: log("The Windows 3D driver \(inf) was not removed: \(Self.outcome(of: removed)).")
                }
            } catch {
                log("The Windows 3D driver \(inf) was not removed: \(Self.words(error))")
                return
            }
        }
    }

    // reg.exe answers 1 for a value that is not there, which is Windows' default already.
    private func resetTimeoutDetection(with agent: any GuestAgent, in passed: inout DriverPass) async {
        let request = WindowsGuestTool.reg.request([
            "delete", WindowsGraphicsDriver.graphicsDriversKey, "/v", WindowsGraphicsDriver.timeoutDetectionValue, "/f",
        ])
        guard let result = try? await runTool(request, with: agent, in: &passed, recovering: true) else { return }
        if result.exitCode == 0 {
            log("TdrDebugMode is back to Windows' default, which resets a GPU that stops answering.")
        }
    }

    // SetupAPI's ERROR_INF_IN_USE_BY_DEVICES, as pnputil exits with it.
    static let infInUseByDevices = Int32(bitPattern: 0xE000_023D)
    static let removalTries = 10

    private static func outcome(of result: GuestCommandResult) -> String {
        output(of: result) ?? "it exited with \(result.exitCode.map(String.init) ?? "nothing")"
    }

    private static func words(_ error: any Error) -> String {
        GuestText.capped(GuestText.printable(String(describing: error)))
    }
}
