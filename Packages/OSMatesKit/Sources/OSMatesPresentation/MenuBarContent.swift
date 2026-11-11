import Foundation
import OSMatesDomain

// What the menu bar extra lists: the agents' questions, this Mac's and its paired Macs', each machine a worker runs or
// is on its way to run, with its actions from the engine, and the library's machines that can start (ADR-0111,
// ADR-0151 point 7, ADR-0155).
public struct MenuBarContent: Hashable, Sendable {
    public enum Service: Hashable, Sendable {
        case ready, loading, unavailable, updating
    }

    // What the extra performs, in the engine's order; Start is a Start submenu's item.
    public enum Action: Hashable, Sendable, CaseIterable {
        case showWindow, openTerminal, takeControl, resumeAgent, endAgentSession, pause, resume, suspend, cancelStart
        case shutDown, start

        init?(_ action: MachineAction) {
            guard let found = Self.allCases.first(where: { $0.machineAction == action }) else { return nil }
            self = found
        }

        // Its title and symbol are the engine's action's.
        public var machineAction: MachineAction {
            switch self {
            case .showWindow: .showWindow
            case .openTerminal: .openTerminal
            case .takeControl: .takeControl
            case .resumeAgent: .resumeAgent
            case .endAgentSession: .endAgentSession
            case .pause: .pause
            case .resume: .resume
            case .suspend: .suspend
            case .cancelStart: .cancelStart
            case .shutDown: .shutDown
            case .start: .start
            }
        }
    }

    public struct Row: Identifiable, Hashable, Sendable {
        public var item: LibraryEntry
        public var status: MachineStatus
        // The engine's groups, which separators part.
        public var groups: [[Action]]
        // A name once per view (ADR-0174).
        public var viewers: [String]

        public var id: VirtualMachineID { item.id }

        public var actions: [Action] { Array(groups.joined()) }

        // Control Center names OSMates for every worker; the extra names the machine (ADR-0099 point 10).
        public var usesMicrophone: Bool { status.overlays.contains(.microphone) }

        init(_ item: LibraryEntry, viewers: [String] = []) {
            self.item = item
            self.viewers = viewers
            status = item.status
            groups = item.actions.items(in: .menuBarExtra)
                .map { group in group.compactMap { Action($0.action) } }
                .filter { !$0.isEmpty }
        }
    }

    // A question as AgentQuestions orders them and the library's badge counts them: this Mac's by its link, a paired
    // Mac's by that Mac's.
    public struct Question: Hashable, Sendable {
        public var request: ApprovalRequest
        public var mac: RemoteDeviceID?

        public init(_ request: ApprovalRequest, mac: RemoteDeviceID? = nil) {
            self.request = request
            self.mac = mac
        }

        public var link: URL {
            mac.map { RemoteApprovalLink(mac: $0, question: request.id).url } ?? request.id.url
        }
    }

    // The question the item names and opens, the one the Agent Question window shows first, and how many wait in all.
    public struct Questions: Hashable, Sendable {
        public var first: WaitingQuestion
        public var count: Int
    }

    public var service: Service
    public var running: [Row]
    public var startable: [LibraryEntry]
    public var questions: Questions?

    // Nothing is listed while osmatesd has not answered, cannot be reached or is of another build. `questions` are in
    // the order the Agent Question window shows them.
    public init(
        items: [LibraryEntry], isLoaded: Bool, isUnreachable: Bool, isUpdating: Bool, questions: [WaitingQuestion] = [],
        viewers: [VirtualMachineID: [String]] = [:]
    ) {
        self.questions = questions.first.map { Questions(first: $0, count: questions.count) }
        service =
            if isUpdating {
                .updating
            } else if isUnreachable {
                .unavailable
            } else if !isLoaded {
                .loading
            } else {
                .ready
            }
        guard service == .ready else {
            running = []
            startable = []
            return
        }
        let ordered = MachineOrder.sorted(items, name: \.name, id: \.id)
        running = ordered.filter(\.isUnderway).map { Row($0, viewers: viewers[$0.id] ?? []) }
        startable = ordered.filter { $0.condition.origin == .library && $0.canStart }
    }

    // This Mac's questions first, the one its link asked for first, then each paired Mac's, as the library counts them.
    @MainActor
    public static func questions(of approvals: ApprovalModel, _ remoteMacs: RemoteMacsModel) -> [Question] {
        let local = approvals.current.map { current in [current] + approvals.questions.filter { $0.id != current.id } }
        let remoteFirst = remoteMacs.current.map { Question($0.question, mac: $0.mac.id) }
        let remote = remoteMacs.macs.flatMap { mac in
            (remoteMacs.approvals[mac.id]?.questions ?? []).map { Question($0, mac: mac.id) }
        }
        return (local ?? []).map { Question($0) } + (remoteFirst.map { [$0] } ?? [])
            + remote.filter { $0 != remoteFirst }
    }

    // The new failure the action left, which the library's alert shows on its machine, selected, with a search that
    // hid it cleared; one that stood before is not the action's.
    @MainActor
    public static func perform(_ action: Action, on item: LibraryEntry, in model: LibraryModel) async
        -> LibraryModel.Failure?
    {
        let before = model.failure?.id
        switch action {
        case .showWindow: await model.showWindowForThePerson(of: item)
        case .openTerminal: await model.openSSH(item, in: .terminal)
        case .takeControl: await model.takeControl(of: item)
        case .resumeAgent: await model.resumeAgent(of: item)
        case .endAgentSession: await model.endAgentSession(of: item)
        case .pause: await model.pause(item)
        case .resume: await model.resumeMachine(item)
        case .suspend: await model.suspend(item)
        case .cancelStart: await model.cancelStart(item)
        case .shutDown: await model.shutDown(item)
        case .start: await model.start(item)
        }
        guard let failure = model.failure, failure.id != before else { return nil }
        model.selection = item.id
        return failure
    }
}
