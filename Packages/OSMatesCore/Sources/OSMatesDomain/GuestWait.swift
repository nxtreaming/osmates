import Foundation

// What the worker knows of a guest whose agent does not answer, without the time the host held the guest (ADR-0071).
public struct GuestSilence: Codable, Hashable, Sendable {
    // Since the agent last answered, or since the guest started when it has not answered since.
    public var agentSilentFor: Duration
    // Since the guest last wrote to its disks; nil while the worker has seen no write.
    public var sinceWrite: Duration?
    // Since the later of the agent's last answer and the guest's last write.
    public var quietFor: Duration
    public var answeredSinceStart: Bool
    // Why the host holds the guest, while it does.
    public var held: String?
    // Why the worker's last attempt to connect to the agent failed.
    public var problem: String?

    public init(
        agentSilentFor: Duration, sinceWrite: Duration? = nil, quietFor: Duration, answeredSinceStart: Bool,
        held: String? = nil, problem: String? = nil
    ) {
        self.agentSilentFor = agentSilentFor
        self.sinceWrite = sinceWrite
        self.quietFor = quietFor
        self.answeredSinceStart = answeredSinceStart
        self.held = held
        self.problem = problem
    }
}

// The last connection's problem may be the agent's own words (ADR-0102).
extension GuestSilence: CustomStringConvertible, HostTextConvertible {
    public var text: HostText {
        var text: HostText =
            answeredSinceStart
            ? "The guest agent has not answered for \(host: agentSilentFor.spoken)"
            : "The guest agent has not answered since the guest started \(host: agentSilentFor.spoken) ago"
        if let sinceWrite {
            text += "; the guest wrote to its disks \(host: sinceWrite.spoken) ago."
        } else {
            text += "."
        }
        if let held {
            text += " The machine is paused: \(host: held); the wait stands still meanwhile."
        }
        if let problem {
            text += " The last connection to the agent failed: \(guest: problem)"
            if !problem.hasSuffix(".") { text += "." }
        }
        return text
    }

    public var description: String {
        text.description
    }
}

// How long a caller waits for a silent agent, by what the guest does meanwhile (ADR-0071).
public struct GuestWait: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        // A program a caller started and follows.
        case following
        // An agent a caller waits for before it asks anything.
        case readiness
    }

    public enum Verdict: Hashable, Sendable {
        case wait
        // The guest stood still too long.
        case stalled
        // The agent was silent too long in all, whatever the guest did.
        case capped
    }

    public var stall: Duration
    public var cap: Duration?
    public var kind: Kind

    public init(stall: Duration, cap: Duration?, kind: Kind) {
        self.stall = stall
        self.cap = cap
        self.kind = kind
    }

    // The agent's silences on a busy host were 11 to 41 s, so 10 quiet minutes is 15 times the longest. Windows writes
    // to its disks all the time, so the hour bounds a guest whose agent is gone while it keeps writing.
    public static let following = GuestWait(stall: .seconds(10 * 60), cap: .seconds(60 * 60), kind: .following)

    // Until the agent first answers after the guest starts, a booting guest that writes to its disks is waited for;
    // after that only the agent's silence counts.
    public static func readiness(_ base: Duration) -> GuestWait {
        GuestWait(stall: base, cap: max(base, .seconds(10 * 60)), kind: .readiness)
    }

    // `vm exec` and an exec job, before they start their program. A booted guest whose agent is gone writes to its
    // disks as a booting one does, so a first answer is waited for 90 s from the start; a start's wait for the agent
    // waits out a long boot.
    public static let exec = GuestWait(stall: .seconds(60), cap: .seconds(90), kind: .readiness)

    public func verdict(_ silence: GuestSilence) -> Verdict {
        if let cap, silence.agentSilentFor >= cap { return .capped }
        return counted(silence) >= stall ? .stalled : .wait
    }

    // The least time before `verdict` can end the wait: the guest's clocks run no faster than the caller's.
    public func timeLeft(_ silence: GuestSilence) -> Duration {
        let toStall = stall - counted(silence)
        guard let cap else { return toStall }
        return min(toStall, cap - silence.agentSilentFor)
    }

    private func counted(_ silence: GuestSilence) -> Duration {
        switch kind {
        case .following: silence.quietFor
        case .readiness: silence.answeredSinceStart ? silence.agentSilentFor : silence.quietFor
        }
    }
}

// The agent once it answers, or what the guest does while it does not.
public struct GuestAgentWait: Codable, Hashable, Sendable {
    public var agent: GuestAgentIdentity?
    public var silence: GuestSilence

    public init(agent: GuestAgentIdentity?, silence: GuestSilence) {
        self.agent = agent
        self.silence = silence
    }
}
