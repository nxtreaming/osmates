// Settings a clone takes together (ADR-0082 point 12). The agent sandbox is a throwaway machine an agent works in,
// with no way to the Mac's files but its workspace, whose agents' sessions are recorded (ADR-0101) and whose sound the
// Mac does not play (ADR-0099). It keeps the source's network settings and does not lock the guest's screen.
public enum MachinePreset: String, Codable, Hashable, Sendable, CaseIterable {
    case agentSandbox = "agent-sandbox"

    public func apply(to request: CloneRequest) -> CloneRequest {
        var request = request
        switch self {
        case .agentSandbox:
            request.isEphemeral = true
            request.shares = []
            request.clipboard = .off
            request.recording = .on
            request.muted = true
        }
        request.preset = self
        return request
    }
}
