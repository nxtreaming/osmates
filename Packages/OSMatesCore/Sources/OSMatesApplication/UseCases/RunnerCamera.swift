import Foundation
import OSMatesDomain

// A machine's camera: the person's settings, which the engine applies at once, whether an agent drives, which
// `noteSoundControl` tells the machine, and what it reports back (ADR-0198).
extension VirtualMachineRunner {
    func applyCamera(_ change: MachineSettingChange, to spec: VirtualMachineSpec) async throws {
        guard let settings = change.applied(to: spec.camera) else { return }
        try await withRunningMachine { try await $0.setCamera(settings) }
    }

    func noteCamera(_ report: CameraReport) async {
        publish { $0.camera = report }
        guard report.state != lastCamera else { return }
        let isFirst = lastCamera == nil
        lastCamera = report.state
        // A machine starts with its camera off or idle, which is no news.
        if isFirst, report.state == .off || report.state == .idle { return }
        await record(.camera(report.state))
    }

    public func cameraStatus() async -> CameraStatus? {
        await machine?.cameraStatus()
    }
}
