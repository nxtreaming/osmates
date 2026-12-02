import Foundation

// What finishing an update does with something that runs (ADR-0093 point 6).
public enum UpdateChoice: String, Codable, Hashable, Sendable, CaseIterable {
    case suspend
    case shutDown
    case wait
    case cancel

    // The bootstrap's rule for a choice another build added (ADR-0093 point 4).
    public init(reading raw: String) {
        self = UpdateChoice(rawValue: raw) ?? .wait
    }
}

// Where an item of the plan is in the drain.
public enum UpdateStep: String, Codable, Hashable, Sendable, CaseIterable {
    case holds
    case suspending
    case shuttingDown
    case cancelling
    case suspended
    case stopped
    case ended
    // A creation the next osmatesd goes on with.
    case paused
    // The step failed; the item holds, with the reason.
    case failed

    public init(reading raw: String) {
        self = UpdateStep(rawValue: raw) ?? .holds
    }
}

public enum UpdateItemKind: String, Codable, Hashable, Sendable, CaseIterable {
    case machine
    // A machine in a worker of another build (ADR-0093 point 14).
    case foreignMachine
    case job
    case creation
    // A kind another build added, which offers no choice.
    case other

    public init(reading raw: String) {
        self = UpdateItemKind(rawValue: raw) ?? .other
    }
}

// What an osmatesd runs that an update has to end or wait for, and the room for suspends (ADR-0093 point 6).
public struct UpdatePlan: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var kind: UpdateItemKind
        // A library machine, which the next osmatesd starts again; one from a spec file is not.
        public var library: Bool
        // It runs on OSMates' engine (ADR-0018).
        public var engine: Bool
        // The engine revision of the build whose worker runs it, which a resume needs to be its own (ADR-0093 point 12).
        public var engineRevision: String?
        public var memory: UInt64
        public var holds: Bool
        // A machine's state, or what a job or a creation does.
        public var state: String
        // Why it cannot suspend now, in SuspendRefusal's words.
        public var refusal: String?
        // The version of the worker of another build that runs it.
        public var build: String?
        public var step: UpdateStep
        public var reason: String?

        public init(
            id: String, name: String, kind: UpdateItemKind, library: Bool = false, engine: Bool = false,
            engineRevision: String? = nil, memory: UInt64 = 0, holds: Bool = true, state: String,
            refusal: String? = nil, build: String? = nil, step: UpdateStep = .holds, reason: String? = nil
        ) {
            self.id = id
            self.name = name
            self.kind = kind
            self.library = library
            self.engine = engine
            self.engineRevision = engineRevision
            self.memory = memory
            self.holds = holds
            self.state = state
            self.refusal = refusal
            self.build = build
            self.step = step
            self.reason = reason
        }

        public var isMachine: Bool { kind == .machine || kind == .foreignMachine }
    }

    public struct Offer: Hashable, Sendable {
        public var id: String
        public var choices: [UpdateChoice]
        public var defaultChoice: UpdateChoice?
        // Why Suspend is not offered, or not the default.
        public var why: String?

        public init(id: String, choices: [UpdateChoice], defaultChoice: UpdateChoice?, why: String? = nil) {
            self.id = id
            self.choices = choices
            self.defaultChoice = defaultChoice
            self.why = why
        }
    }

    // The memory a suspend saves, and 1 GiB more, as a suspend checks (ADR-0064).
    public static let suspendMargin: UInt64 = 1 << 30
    public static let roomForAll = "Not enough room to suspend every machine."
    public static let fromSpecFile = "Started from a spec file; the new OSMates has no record to start it from."

    public var phase: UpdatePhase
    // Bytes the library's volume has for important use.
    public var room: UInt64
    public var items: [Item]

    public init(phase: UpdatePhase, room: UInt64, items: [Item]) {
        self.phase = phase
        self.room = room
        self.items = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public var holding: [Item] { items.filter(\.holds) }

    // In name order: Suspend is the default while the room covers each machine that defaults to it and those before
    // it. `engineRevision` is the new build's.
    public func offers(engineRevision: String?) -> [Offer] {
        var reserved: UInt64 = 0
        return items.map { item in
            guard item.holds else { return Offer(id: item.id, choices: [], defaultChoice: nil) }
            switch item.kind {
            case .job:
                return Offer(id: item.id, choices: [.wait, .cancel], defaultChoice: .wait)
            case .creation:
                return Offer(id: item.id, choices: [.wait, .cancel], defaultChoice: .wait)
            case .other:
                return Offer(id: item.id, choices: [], defaultChoice: nil)
            case .machine, .foreignMachine:
                if item.state == VirtualMachineState.stopping.rawValue {
                    return Offer(id: item.id, choices: [.wait], defaultChoice: .wait)
                }
                guard item.library else {
                    return Offer(
                        id: item.id, choices: [.shutDown, .wait], defaultChoice: .wait, why: Self.fromSpecFile)
                }
                let needed = item.memory + Self.suspendMargin
                if let why = suspendRefusal(of: item, needing: needed, engineRevision: engineRevision) {
                    return Offer(id: item.id, choices: [.shutDown, .wait], defaultChoice: .wait, why: why)
                }
                guard reserved + needed <= room else {
                    return Offer(
                        id: item.id, choices: [.suspend, .shutDown, .wait], defaultChoice: .wait, why: Self.roomForAll)
                }
                reserved += needed
                return Offer(id: item.id, choices: [.suspend, .shutDown, .wait], defaultChoice: .suspend)
            }
        }
    }

    // Wait always goes; the drain takes no choice for an item that ended or whose step is under way.
    public func refusals(of choices: [String: UpdateChoice], engineRevision: String?) -> [String] {
        zip(items, offers(engineRevision: engineRevision)).compactMap { item, offer in
            guard item.holds, item.step == .holds || item.step == .failed, let choice = choices[item.id],
                choice != .wait, !offer.choices.contains(choice)
            else { return nil }
            let offered = offer.choices.isEmpty ? "no choice" : offer.choices.map(\.rawValue).joined(separator: ", ")
            return "\(item.name) (\(item.id)) takes \(offered), not \(choice.rawValue)."
                + (offer.why.map { " \($0)" } ?? "")
        }
    }

    private func suspendRefusal(of item: Item, needing needed: UInt64, engineRevision: String?) -> String? {
        if let refusal = item.refusal {
            return "It cannot be suspended: \(refusal)."
        }
        if item.engine, item.engineRevision != engineRevision {
            return "This update changes the OSMates engine, which does not resume memory an earlier engine saved."
        }
        if needed > room {
            return "The library's volume has no room for its memory."
        }
        return nil
    }
}
