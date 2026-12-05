import Foundation

// What the person came for, which the welcome's first page asks: it picks the first machine and whether the welcome
// asks to connect an agent (ADR-0236).
public enum WelcomeGoal: String, Codable, CaseIterable, Hashable, Sendable {
    case desktop
    case agents
    case both

    public var includesDesktop: Bool { self != .agents }

    public var includesAgents: Bool { self != .desktop }

    // An agent app on this Mac says its owner likely wants both; the person changes it with one click.
    public static func suggested(agentAppFound: Bool) -> WelcomeGoal {
        agentAppFound ? .both : .desktop
    }
}
