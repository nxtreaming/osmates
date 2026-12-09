import Foundation
import OSMatesDomain

// Windows on the firmware framebuffer while its agent answers is its basic display: the virtio GPU stopped or its
// driver never started. A stop screen draws there too, and its agent never answers again before the reset, so a fall
// back counts only once a heartbeat sent after the engine's report is answered (ADR-0114).
extension VirtualMachineRunner {
    struct BootDisplay {
        // A firmware report that waits for the agent.
        var fallBackSince: SuspendingClock.Instant?
        // The engine reported the firmware in this boot, and the runner recorded a fall back.
        var reportedFallBack = false
        var recordedFallBack = false
        // The boot's first login screen or sign-in was looked at.
        var loginChecked = false
    }

    static let gpuStopped =
        "the virtio GPU stopped presenting; Windows shows its basic display on the firmware framebuffer"
    static let gpuDidNotStart = "the virtio GPU's driver did not start in this boot"

    // Nothing while the machine stops; a pass holds its reports, as Basic Display serves while a driver installs, and
    // so does a GPU stopped for a save (ADR-0248).
    func noteDisplaySource(_ source: DisplaySource) async {
        guard !isShuttingDown else { return }
        guard !isInstallingDrivers, !gpuStoppedForSave, !gpuStartIsDue else {
            heldDisplaySource = source
            return
        }
        switch source {
        case .firmware:
            bootDisplay.reportedFallBack = true
            bootDisplay.fallBackSince = guestNow
        case .gpu:
            bootDisplay.fallBackSince = nil
            guard bootDisplay.recordedFallBack else { return }
            bootDisplay.recordedFallBack = false
            publish { $0.displaySource = .gpu }
            await record(.displayRecovered)
        }
    }

    func judgeHeldDisplaySource() async {
        guard let held = heldDisplaySource else { return }
        heldDisplaySource = nil
        await noteDisplaySource(held)
    }

    // A heartbeat sent after the report was answered.
    func judgeFallBack(answeredAfter sent: SuspendingClock.Instant) async {
        guard let since = bootDisplay.fallBackSince, sent >= since, !isShuttingDown, !isInstallingDrivers else {
            return
        }
        bootDisplay.fallBackSince = nil
        await recordFallBack(Self.gpuStopped)
    }

    // A reset ends the boot, with whatever its display showed; Windows starts a GPU stopped for a save by itself.
    func displayRestarted() async {
        gpuStoppedForSave = false
        gpuStartIsDue = false
        bootDisplay = BootDisplay()
        heldDisplaySource = nil
        publish { $0.displaySource = nil }
    }

    // A login screen or sign-in on the firmware framebuffer, `gpuDrawsAfterLogin` later, is a GPU whose driver did not
    // start; once a boot, and not where the engine reported a fall back.
    func checkGPUDrew() {
        guard !bootDisplay.loginChecked, let spec = assignment?.spec, spec.boot.engine == .hypervisor,
            spec.guestSystem == .windows, spec.hasVirtioGPU
        else { return }
        bootDisplay.loginChecked = true
        let boot = guestRestarts
        let wait = timing.gpuDrawsAfterLogin
        Task { [weak self, clock = timing.clock] in
            try? await clock.sleep(for: wait)
            await self?.judgeGPUDrew(inBoot: boot)
        }
    }

    private func judgeGPUDrew(inBoot boot: Int) async {
        guard guestRestarts == boot, !bootDisplay.reportedFallBack, !isShuttingDown, !isInstallingDrivers,
            let machine, await machine.isRunning, (try? await machine.displayState())?.source == .firmware
        else { return }
        bootDisplay.reportedFallBack = true
        await recordFallBack(Self.gpuDidNotStart)
    }

    private func recordFallBack(_ reason: String) async {
        guard !bootDisplay.recordedFallBack else { return }
        bootDisplay.recordedFallBack = true
        publish { $0.displaySource = .firmware }
        log("The display fell back to the firmware framebuffer: \(reason).")
        await record(.displayFellBack(reason: reason))
    }
}
