import Foundation

// How a run's frames leave: through Virtualization.framework's own attachment, never reaching the worker, or across
// the worker's filter. Chosen as the run begins from its disk and kept until it ends (ADR-0086 decisions 1 and 3).
public enum EgressPath: String, Codable, Hashable, Sendable, CaseIterable {
    case direct
    case filtered

    // Engine runs always cross the filter; a Virtualization.framework run does when its policy limits it.
    public static func atStart(engine: VirtualMachineEngineKind, policy: EgressPolicy) -> EgressPath {
        switch engine {
        case .hypervisor: .filtered
        case .virtualization: policy.isFiltering ? .filtered : .direct
        }
    }
}

// A run's network now: its path, or a direct run whose attachment was taken off on purpose.
public enum EgressRunState: String, Codable, Hashable, Sendable, CaseIterable {
    case direct
    case filtered
    case detached

    // What a running machine does with a new policy (ADR-0086 decision 4): a filtered run applies every policy in its
    // filter; a direct run takes its attachment off for blocked and allowlist, and back on for open.
    public func after(_ policy: EgressPolicy) -> EgressRunChange {
        switch (self, policy.mode) {
        case (.filtered, _):
            EgressRunChange(state: .filtered, link: .applyInFilter, applied: .live)
        case (.direct, .open):
            EgressRunChange(state: .direct, link: .none, applied: .live)
        case (.direct, .blocked):
            EgressRunChange(state: .detached, link: .detach, applied: .detached)
        case (.direct, .allowlist):
            EgressRunChange(state: .detached, link: .detach, applied: .detachedUntilRestart)
        case (.detached, .open):
            EgressRunChange(state: .direct, link: .attach, applied: .live)
        case (.detached, .blocked):
            EgressRunChange(state: .detached, link: .none, applied: .detached)
        case (.detached, .allowlist):
            EgressRunChange(state: .detached, link: .none, applied: .detachedUntilRestart)
        }
    }

    // What the run's memory records when it is saved.
    public var saved: SavedNetworkPath {
        switch self {
        case .direct: .direct
        case .filtered: .filtered
        case .detached: .detached
        }
    }

    public var path: EgressPath {
        self == .filtered ? .filtered : .direct
    }
}

public struct EgressRunChange: Hashable, Sendable {
    public enum Link: Hashable, Sendable {
        case none
        case applyInFilter
        case detach
        case attach
    }

    public var state: EgressRunState
    public var link: Link
    public var applied: EgressApplied

    public init(state: EgressRunState, link: Link, applied: EgressApplied) {
        self.state = state
        self.link = link
        self.applied = applied
    }
}

// The path saved memory was saved on. Memory is never restored across paths: a direct or detached save resumes on
// the direct configuration, a filtered one on the filtered (ADR-0086 decision 3).
public enum SavedNetworkPath: String, Codable, Hashable, Sendable, CaseIterable {
    case direct
    case detached
    case filtered

    // ADR-0086 decision 3's table: the configuration's path, whether the attachment goes before the guest runs, and whether a
    // detached save gets a new attachment once it runs.
    public func resume(under policy: EgressPolicy) -> SavedResume {
        switch (self, policy.mode) {
        case (.filtered, _):
            SavedResume(path: .filtered, detachesBeforeResume: false, attachesAfter: false, state: .filtered)
        case (.direct, .open):
            SavedResume(path: .direct, detachesBeforeResume: false, attachesAfter: false, state: .direct)
        case (.detached, .open):
            SavedResume(path: .direct, detachesBeforeResume: true, attachesAfter: true, state: .direct)
        case (.direct, .blocked), (.detached, .blocked):
            SavedResume(path: .direct, detachesBeforeResume: true, attachesAfter: false, state: .detached)
        case (.direct, .allowlist), (.detached, .allowlist):
            SavedResume(
                path: .direct, detachesBeforeResume: true, attachesAfter: false, state: .detached, restartNeeded: true)
        }
    }
}

public struct SavedResume: Hashable, Sendable {
    public var path: EgressPath
    public var detachesBeforeResume: Bool
    public var attachesAfter: Bool
    public var state: EgressRunState
    public var restartNeeded: Bool

    public init(
        path: EgressPath, detachesBeforeResume: Bool, attachesAfter: Bool, state: EgressRunState,
        restartNeeded: Bool = false
    ) {
        self.path = path
        self.detachesBeforeResume = detachesBeforeResume
        self.attachesAfter = attachesAfter
        self.state = state
        self.restartNeeded = restartNeeded
    }
}
