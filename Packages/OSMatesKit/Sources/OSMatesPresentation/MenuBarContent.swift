import Foundation
import OSMatesDomain

// What the menu bar extra lists: each machine a worker runs or is on its way to run, with the actions the library's and
// the window's rules allow, and the library's machines that can start (ADR-0111).
public struct MenuBarContent: Hashable, Sendable {
    public enum Service: Hashable, Sendable {
        case ready, loading, unavailable, updating
    }

    public enum Indicator: Hashable, Sendable {
        case running, paused, starting, stopping, microphone
    }

    // In the menu's order; Start is a Start submenu's item.
    public enum Action: Hashable, Sendable {
        case showWindow, openTerminal, takeControl, resumeAgent, pause, resume, suspend, cancelStart, shutDown, start
    }

    public struct Row: Identifiable, Hashable, Sendable {
        public var item: LibraryEntry
        public var indicator: Indicator
        public var hostHold: String?
        public var usesMicrophone: Bool
        public var actions: [Action]

        public var id: VirtualMachineID { item.id }

        init(_ item: LibraryEntry) {
            self.item = item
            usesMicrophone = item.microphone?.reachesGuest == true
            hostHold = item.hostHold
            indicator =
                if usesMicrophone {
                    .microphone
                } else {
                    switch item.state {
                    case .running: .running
                    case .paused: .paused
                    case .stopping: .stopping
                    default: .starting
                    }
                }
            actions = Self.actions(of: item)
        }

        // A host's hold at a failed write keeps Show Window only, whose window asks before Force Stop.
        static func actions(of item: LibraryEntry) -> [Action] {
            var actions: [Action] = []
            if item.canShowWindow {
                actions.append(.showWindow)
            } else if item.isHeadless, item.canOpenSSH {
                actions.append(.openTerminal)
            }
            if item.canTakeControl {
                actions.append(.takeControl)
            } else if item.canResumeAgent {
                actions.append(.resumeAgent)
            }
            if item.canPause {
                actions.append(.pause)
            } else if item.canResumeMachine {
                actions.append(.resume)
            }
            if item.canSuspend {
                actions.append(.suspend)
            }
            if item.canCancelStart {
                actions.append(.cancelStart)
            }
            if item.canShutDown, !item.shutDownStopsAtOnce {
                actions.append(.shutDown)
            }
            return actions
        }
    }

    public var service: Service
    public var running: [Row]
    public var startable: [LibraryEntry]

    // Nothing is listed while osmatesd has not answered, cannot be reached or is of another build.
    public init(items: [LibraryEntry], isLoaded: Bool, isUnreachable: Bool, isUpdating: Bool) {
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
        let byName = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        running = byName.filter(\.isUnderway).map(Row.init)
        startable = byName.filter { $0.canStart && !$0.isTemporary }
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
