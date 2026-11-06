import Foundation
import OSMatesDomain

// What the menu bar extra lists: the agents' questions, this Mac's and its paired Macs', each machine a worker runs or
// is on its way to run, with its actions from the engine, and the library's machines that can start (ADR-0111,
// ADR-0151 point 7).
public struct MenuBarContent: Hashable, Sendable {
    public enum Service: Hashable, Sendable {
        case ready, loading, unavailable, updating
    }

    public enum Indicator: Hashable, Sendable {
        case running, paused, starting, stopping, microphone
    }

    // What the extra performs, in the engine's order; Start is a Start submenu's item. The engine's End Agent Session
    // waits for the extra's menu to name it.
    public enum Action: Hashable, Sendable {
        case showWindow, openTerminal, takeControl, resumeAgent, pause, resume, suspend, cancelStart, shutDown, start

        init?(_ action: MachineAction) {
            switch action {
            case .showWindow: self = .showWindow
            case .openTerminal: self = .openTerminal
            case .takeControl: self = .takeControl
            case .resumeAgent: self = .resumeAgent
            case .pause: self = .pause
            case .resume: self = .resume
            case .suspend: self = .suspend
            case .cancelStart: self = .cancelStart
            case .shutDown: self = .shutDown
            case .start: self = .start
            default: return nil
            }
        }
    }

    public struct Row: Identifiable, Hashable, Sendable {
        public var item: LibraryEntry
        public var status: MachineStatus
        public var indicator: Indicator
        public var hostHold: String?
        public var usesMicrophone: Bool
        public var actions: [Action]

        public var id: VirtualMachineID { item.id }

        init(_ item: LibraryEntry) {
            self.item = item
            status = item.status
            usesMicrophone = status.overlays.contains(.microphone)
            hostHold = item.hostHold
            indicator =
                if usesMicrophone {
                    .microphone
                } else {
                    switch status.phase {
                    case .running: .running
                    case .paused: .paused
                    case .stopping: .stopping
                    default: .starting
                    }
                }
            actions = item.actions.items(in: .menuBarExtra).joined().compactMap { Action($0.action) }
        }
    }

    // An agent's question, which its item opens: this Mac's by its link, a paired Mac's by that Mac's.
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

    // The question the item names and opens, the one the library's sheet shows first, and how many wait in all.
    public struct Questions: Hashable, Sendable {
        public var first: Question
        public var count: Int
    }

    public var service: Service
    public var running: [Row]
    public var startable: [LibraryEntry]
    public var questions: Questions?

    // Nothing is listed while osmatesd has not answered, cannot be reached or is of another build. `questions` are in
    // the order the library's sheet shows them.
    public init(
        items: [LibraryEntry], isLoaded: Bool, isUnreachable: Bool, isUpdating: Bool, questions: [Question] = []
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
        running = ordered.filter(\.isUnderway).map(Row.init)
        startable = ordered.filter { $0.condition.origin == .library && $0.canStart }
    }

    // This Mac's questions first, its sheet's own first, then each paired Mac's, as the library shows them.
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

    // The new failure the action left, which the library's alert shows on its machine; one that stood before is not
    // the action's.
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
