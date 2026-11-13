import Foundation
import OSMatesDomain

// A machine's sound: the person's settings and whether an agent drives, which the machine applies, at once on the engine
// and from the next start on Virtualization.framework, and what it reports back (ADR-0099, ADR-0144).
extension VirtualMachineRunner {
    func applySound(_ change: MachineSettingChange, to spec: VirtualMachineSpec) async throws {
        guard let settings = change.applied(to: spec.sound) else { return }
        try await withRunningMachine { try await $0.setSound(settings) }
    }

    // Once the machine is made, before it starts or restores, and each time an agent's lease starts driving it or
    // stops. Another change may land while one is on its way, so it goes again until the machine has the last.
    func noteSoundControl() async {
        guard let machine, let spec = assignment?.spec, spec.takesSound || spec.takesCamera else { return }
        var told: Bool?
        while told != agentDrives {
            let drives = agentDrives
            await machine.setAgentDrives(drives)
            told = drives
        }
    }

    func noteSound(_ report: SoundReport) async {
        publish { $0.sound = report }
        guard report.microphone != lastMicrophone else { return }
        let isFirst = lastMicrophone == nil
        lastMicrophone = report.microphone
        // A machine starts with its microphone off or idle, which is no news.
        if isFirst, report.microphone == .off || report.microphone == .idle { return }
        await record(.microphone(report.microphone))
    }

    func noteSoundUnavailable(_ reason: String) async {
        log("The Mac's sound is unavailable: \(reason)")
        await record(.soundUnavailable(reason: reason))
    }

    public func soundStatus() async -> SoundStatus? {
        await machine?.soundStatus()
    }

    private var agentDrives: Bool {
        control.map { !$0.isPaused } ?? false
    }
}
