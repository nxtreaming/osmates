// Settings a clone takes together (ADR-0082 point 12). The agent sandbox is a throwaway machine an agent works in,
// with no way to the Mac's files but its workspace; SF-09 adds its egress allowlist and screen lock.
public enum MachinePreset: String, Codable, Hashable, Sendable, CaseIterable {
    case agentSandbox = "agent-sandbox"

    public func apply(to request: CloneRequest) -> CloneRequest {
        var request = request
        switch self {
        case .agentSandbox:
            request.isEphemeral = true
            request.shares = []
            request.clipboard = .off
        }
        request.preset = self
        return request
    }
}
