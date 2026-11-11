import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A machine on a paired Mac: the app's display, with the agent's pointer and the view's state over it (ADR-0174).
public struct RemoteMachineView<Display: View>: View {
    @Bindable private var model: RemoteMachineModel
    private let display: Display
    private let openAgain: () -> Void

    public init(model: RemoteMachineModel, openAgain: @escaping () -> Void, @ViewBuilder display: () -> Display) {
        self.model = model
        self.openAgain = openAgain
        self.display = display()
    }

    public var body: some View {
        ZStack {
            if model.isOpen {
                display
                    .overlay {
                        RemoteAgentPointer(
                            holder: model.lease?.name, pointer: model.agentPointer,
                            place: model.agentPointerPlace.map { CGPoint(x: $0.x, y: $0.y) })
                    }
                    .opacity(model.heldReason == nil ? 1 : 0.3)
                    .accessibilityHidden(model.heldReason != nil)
            }
            state
        }
        .frame(minWidth: 480, minHeight: 300)
        .navigationTitle(model.machine.name)
        .navigationSubtitle(RemoteMachineWords.subtitle(model))
        .toolbar { toolbar }
        .alert(
            model.actionFailure.map { RemoteMachineWords.failureTitle($0, machine: model.machine.name) } ?? "",
            isPresented: Binding(get: { model.actionFailure != nil }, set: { if !$0 { model.actionFailure = nil } })
        ) {
            Button(RemoteMachineWords.ok, role: .cancel) { model.actionFailure = nil }
                .keyboardShortcut(.defaultAction)
        } message: {
            if let failure = model.actionFailure {
                Text(verbatim: RemoteMachineWords.failureMessage(failure, machine: model.machine.name))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remoteMachine.window")
    }

    @ViewBuilder private var state: some View {
        switch model.phase {
        case .opening:
            ProgressView(RemoteMachineWords.connecting(to: model.macName))
                .accessibilityIdentifier("remoteMachine.opening")
        case .showing:
            EmptyView()
        case .held:
            if let explanation = model.heldExplanation {
                ContentUnavailableView {
                    Label {
                        Text(verbatim: explanation.problem.description)
                    } icon: {
                        Image(systemName: "pause.circle")
                    }
                } description: {
                    if let suggestion = explanation.suggestion {
                        Text(verbatim: suggestion)
                    }
                } actions: {
                    if model.heldOffersSignIn {
                        Button(RemoteMachineWords.signIn) {
                            Task { await model.signIn(assumingLocked: model.heldReason == .locked) }
                        }
                        .disabled(model.isSigningIn)
                    }
                }
                .accessibilityIdentifier("remoteMachine.held")
            }
        case .ended(let end):
            ContentUnavailableView {
                Label(
                    RemoteMachineWords.ended(end, machine: model.machine.name, mac: model.macName),
                    systemImage: "rectangle.slash")
            } description: {
                Text(RemoteMachineWords.whatToDo(after: end, mac: model.macName))
            } actions: {
                if end == .machineStopped {
                    startButton
                }
                Button(RemoteMachineWords.openAgain, action: openAgain)
            }
            .accessibilityIdentifier("remoteMachine.ended")
        case .refused(let explanation):
            ContentUnavailableView {
                Label {
                    Text(verbatim: explanation.problem.description)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                if let suggestion = explanation.suggestion {
                    Text(verbatim: suggestion)
                }
            } actions: {
                if model.isMachineOff {
                    startButton
                }
                Button(RemoteMachineWords.openAgain, action: openAgain)
            }
            .accessibilityIdentifier("remoteMachine.refused")
        }
    }

    // A start opens the view again once the other Mac runs the machine.
    private var startButton: some View {
        Button(model.startAction.title) {
            Task { await model.start() }
        }
        .help(model.startAction.help)
        .disabled(!model.canStart)
        .accessibilityIdentifier("remoteMachine.startAgain")
    }

    // The library toolbar's one lifecycle button, then the machine window's Keys and control row (ADR-0048, ADR-0085).
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.isMachineOff {
                button(model.startAction, enabled: model.canStart, identifier: "remoteMachine.start") {
                    await model.start()
                }
            } else {
                button(.shutDown, enabled: model.canShutDown, identifier: "remoteMachine.shutDown") {
                    await model.shutDown()
                }
            }
            Menu {
                RemoteSendKeysItems(model: model)
            } label: {
                Label(SendKeysWords.toolbarLabel, systemImage: "keyboard")
            }
            .help(SendKeysWords.toolbarHelp)
            .disabled(!model.canSendKeys)
            .accessibilityIdentifier("remoteMachine.keys")
            if model.canResumeAgent {
                button(.resumeAgent, enabled: true, identifier: "remoteMachine.resumeAgent") {
                    await model.resumeAgent()
                }
                button(.endAgentSession, enabled: model.canEndAgentSession, identifier: "remoteMachine.end") {
                    await model.endAgentSession()
                }
                button(.undoAgentSession, enabled: model.canUndoAgentSession, identifier: "remoteMachine.undo") {
                    await model.undoAgentSession()
                }
            } else {
                button(.takeControl, enabled: model.canTakeControl, identifier: "remoteMachine.takeControl") {
                    await model.takeControl()
                }
            }
            if model.machine.system == .macOS || model.machine.system == .windows {
                Button {
                    Task { await model.signIn(assumingLocked: false) }
                } label: {
                    Label(RemoteMachineWords.signIn, systemImage: "person.badge.key")
                }
                .help(RemoteMachineWords.signInHelp(mac: model.macName))
                .disabled(!model.canSignIn)
                .accessibilityIdentifier("remoteMachine.signIn")
            }
        }
    }

    private func button(
        _ action: MachineAction, enabled: Bool, identifier: String, perform: @escaping @MainActor () async -> Void
    ) -> some View {
        Button {
            Task { await perform() }
        } label: {
            Label(action.title, systemImage: action.symbolName)
        }
        .help(RemoteMachineWords.help(of: action, mac: model.macName))
        .disabled(!enabled)
        .accessibilityIdentifier(identifier)
    }
}

public enum RemoteMachineWords {
    public static var signIn: String { String(localized: "Sign In", bundle: .module) }
    public static var openAgain: String { String(localized: "Open Again", bundle: .module) }
    public static var ok: String { String(localized: "OK", bundle: .module) }
    public static var notListed: String { String(localized: "This Machine Isn’t Listed", bundle: .module) }
    public static var notListedDescription: String {
        String(
            localized: "The paired Mac doesn’t list it now. Open it again from Remote Macs in the library.",
            bundle: .module)
    }

    // The window has no I/O menu, so while VoiceOver keeps Control-Option, leaving the window releases the keyboard.
    public static func displayHelp(releasesWithChord: Bool) -> String {
        releasesWithChord
            ? String(
                localized:
                    "Click the display to send keys to the machine. Press Control-Option to release the keyboard. While an agent uses the machine, click, scroll or type in it to take control.",
                bundle: .module)
            : String(
                localized:
                    "Click the display to send keys to the machine. Switch to another window to release the keyboard. While an agent uses the machine, click, scroll or type in it to take control.",
                bundle: .module)
    }

    public static func signInHelp(mac: String) -> String {
        String(localized: "Type the password “\(mac)” keeps for this machine", bundle: .module)
    }

    public static func connecting(to mac: String) -> String {
        String(localized: "Connecting to “\(mac)”…", bundle: .module)
    }

    // Who drives the machine, else the Mac it runs on.
    @MainActor
    public static func subtitle(_ model: RemoteMachineModel) -> String {
        guard let lease = model.lease else { return String(localized: "On “\(model.macName)”", bundle: .module) }
        return lease.isPaused
            ? String(localized: "You have control. “\(lease.name)” is paused.", bundle: .module)
            : String(localized: "\(lease.holder) is using this machine.", bundle: .module)
    }

    public static func ended(_ end: RemoteViewEnd, machine: String, mac: String) -> String {
        switch end {
        case .closed: String(localized: "The View of “\(machine)” Ended", bundle: .module)
        case .machineStopped: String(localized: "“\(machine)” Stopped", bundle: .module)
        case .inputOverflow, .inputStalled: String(localized: "Input Didn’t Reach “\(machine)”", bundle: .module)
        case .malformed: String(localized: "The View of “\(machine)” Broke Off", bundle: .module)
        case .notAllowed: String(localized: "“\(mac)” No Longer Lets This Mac In", bundle: .module)
        }
    }

    public static func whatToDo(after end: RemoteViewEnd, mac: String) -> String {
        switch end {
        case .closed:
            String(
                localized: "“\(mac)” closed the connection. Open the view again once it can be reached.",
                bundle: .module)
        case .machineStopped:
            String(localized: "Start it on “\(mac)” from here, and the view opens again.", bundle: .module)
        case .inputOverflow:
            String(localized: "More input came than “\(mac)” takes at once. Open the view again.", bundle: .module)
        case .inputStalled:
            String(
                localized:
                    "Input waited more than 10 seconds for “\(mac)”, so the view ended rather than let it land late. Check the network between the two Macs, then open the view again.",
                bundle: .module)
        case .malformed:
            String(
                localized:
                    "A message didn’t fit the view. Open the view again; if it happens again, update OSMates on both Macs.",
                bundle: .module)
        case .notAllowed:
            String(localized: "Pair the two Macs again in Settings > Remote.", bundle: .module)
        }
    }

    public static func failureTitle(_ failure: RemoteMachineModel.ActionFailure, machine: String) -> String {
        switch failure {
        case .signInFailed, .refused(.signIn, _): String(localized: "“\(machine)” was not signed in", bundle: .module)
        case .refused(.takeControl, _): String(localized: "Control was not taken", bundle: .module)
        case .refused(.resumeAgent, _): String(localized: "The agent was not resumed", bundle: .module)
        case .refused(.endAgentSession, _): String(localized: "The agent’s session did not end", bundle: .module)
        case .noSessionSnapshot, .refused(.undoAgentSession, _):
            String(localized: "The agent’s session was not undone", bundle: .module)
        case .refused(.power(.start), _): String(localized: "“\(machine)” did not start", bundle: .module)
        case .refused(.power(.shutDown), _): String(localized: "“\(machine)” did not shut down", bundle: .module)
        case .refused(.power(.suspend), _): String(localized: "“\(machine)” was not suspended", bundle: .module)
        }
    }

    // osmatesd's words as it gives them, or the system's refusal of the password.
    public static func failureMessage(_ failure: RemoteMachineModel.ActionFailure, machine: String) -> String {
        switch failure {
        case .signInFailed:
            String(
                localized: "The machine didn’t take the password. Sign in at the machine’s window on its own Mac.",
                bundle: .module)
        case .noSessionSnapshot:
            String(localized: "“\(machine)” has no snapshot of an agent’s session to return to.", bundle: .module)
        case .refused(_, let text): text
        }
    }

    // The machine's memory is saved on the Mac that runs it.
    public static func help(of action: MachineAction, mac: String) -> String {
        switch action {
        case .suspend: String(localized: "Save the machine’s memory on “\(mac)” and turn it off", bundle: .module)
        default: action.help
        }
    }

    // The machine window's question, with the Mac that keeps the machine and the copies (ADR-0077 point 10).
    @MainActor
    public static func undoAgentSession(_ undo: RemoteSessionUndo, of model: RemoteMachineModel) -> ConfirmationWords {
        let state = model.machine.state
        return ConfirmationWords.undoAgentSession(
            agent: undo.agent ?? model.lease?.name ?? String(localized: "the agent", bundle: .module),
            machine: model.machine.name, returnsTo: undo.createdAt,
            isRunning: state == .running || state == .paused || state == .stopping, savedFirst: undo.savedFirst,
            host: model.macName)
    }
}
