import Foundation
import OSMatesDomain

// A stopped library machine is recorded too; the screen is the one an agent gets (ADR-0101).
extension VirtualMachineSupervisor: RecordingSource {
    public func recorded(_ machine: AuditMachine) async -> RecordedMachine? {
        await libraryMachine(machine).map(RecordedMachine.init)
    }

    public func lease(of machine: VirtualMachineID) async -> MachineLease? {
        currentLease(of: machine)
    }

    public func startVideo(of id: VirtualMachineID, into file: URL, session: AgentSessionID, limits: VideoLimits)
        async throws -> Bool
    {
        guard let control = videoWorker(of: id, running: true) else { return false }
        try await answeredVideo(by: id, call: "the recording's video") {
            try await control.startVideo(into: file, session: session, limits: limits)
        }
        return true
    }

    public func accessibilityTree(of id: VirtualMachineID) async throws -> AccessibilityTree {
        let read = try await accessibilityRead(.tree(AccessibilityTreeRequest(scope: .screen), mode: .full), of: id)
        guard let tree = read.tree else {
            throw ServiceError.controlFailed("The worker sent changes for a read of a whole tree.")
        }
        return tree
    }

    public func stopVideo(of id: VirtualMachineID, session: AgentSessionID) async -> VideoSummary? {
        guard let control = videoWorker(of: id, running: false) else { return nil }
        return try? await answeredVideo(by: id, call: "the end of the recording's video") {
            try await control.stopVideo(session: session)
        }
    }
}
